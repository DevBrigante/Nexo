import Foundation
import NexoProtocol

/// The only connection to the service, shared by all the projects, and what it says about their terminals.
@MainActor
final class ServiceConnection {
    /// Outcome of an automatic shell-reopen batch.
    enum AutomaticReopenResult: Equatable, Sendable {
        /// Another reopen was already running, the task was already cancelled, or there was no client.
        case notStarted
        /// Cancelled or disconnected before every shell in the batch was tried.
        case interrupted
        /// Every shell in the batch was tried, even if the service refused some.
        case completed
    }

    private enum State {
        case disconnected
        case connected(NexoClient)
        /// Nothing is tried again until the person asks.
        case noService
        /// It stays as it is until the person says so.
        case otherVersion
        /// The service ended for this window, and nothing connects again.
        case ended
    }

    private let environment: () -> WindowEnvironment
    lazy var openings = OpeningHistory(
        base: environment().base, boot: environment().bootSession(), clock: environment().openingClock
    )
    private let theme: () -> Theme
    private let notices: NoticeBoard
    private let questions: QuestionBoard
    private var state = State.disconnected { didSet { onStateChange?() } }
    private var attempt: Task<NexoClient?, Never>?
    /// Each connection has a number: whatever still arrives from an old one is ignored.
    private var generation = 0
    /// What changed between the list of terminals leaving the service and this connection being ready.
    private var earlyEvents: [Event] = []
    /// The service that knows of every cut and is getting its list ready. With the list it lets go what waited for a window, and so what
    /// the person cuts meanwhile does not wait for it.
    private var listing: NexoClient?

    /// Every terminal the service has, of every project, in the order they were opened.
    private(set) var terminals: [TerminalState] = []
    /// The ones there were when the service stopped.
    private var terminalsBefore: [TerminalState] = []
    /// The last session is of a newer version and stays on the disk as it is, and so do the places of its terminals.
    private(set) var keepsLayoutFiles = false
    /// The last session could not be read, and its terminals may still come back in the next service.
    private(set) var keepsPlaces = false

    /// The service stopped and has not come back yet.
    private var isRecovering = false
    /// The folders of removals that stopped halfway, as the service last told.
    private(set) var stranded: [StrandedFolder] = []
    /// What the agents wait for the person to say, from the oldest to the newest.
    private(set) var handoffs: [HandoffQuestion] = [] { didSet { if handoffs != oldValue { onHandoffsChange?() } } }
    /// What goes on between the terminals that the person connected.
    private(set) var wires = WireLedger() { didSet { if wires != oldValue { onWiresChange?() } } }
    /// The same for the groups, with the conversations of the ones that ended.
    private(set) var groups = GroupLedger() { didSet { if groups != oldValue { onGroupsChange?() } } }
    /// What the person cut there, and no service has confirmed. It outlives the connection.
    private let cuts = PendingCuts()
    /// The groups where something had been said when the connection fell. The next service tells of none that ends before its list.
    private var groupsWithTalk: Set<UUID> = []
    /// For `onGroupUndone`, once there is a connection.
    private var undoneGroups: [(id: UUID, withTalk: Bool)] = []
    /// What Nexo last refused to an agent of each kind, and when.
    private(set) var handoffRefusals: [Agent: (refusal: HandoffRefusal, date: Date)] = [:]
    /// The ones that wait where Nexo put them, and that the person already saw. The service goes on telling them.
    private var seenFolders: [StrandedFolder] = []
    /// The ones that the person dismissed, wherever they are said to be now. One leaves when the service did not take it.
    private var dismissedFolders: Set<UUID> = []
    private var lastRecovery: ContinuousClock.Instant?
    /// The service was asked to end, so the connection is going to close.
    private var isEnding = false
    private var isAskingAboutOtherVersion = false
    /// How many calls of `reopen` have not ended, and who waits for all of them.
    private var reopenings = 0
    private var waitingForShells: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// At most one automatic reopen batch runs at a time; explicit choices cancel and wait for it first.
    private var automaticReopen: (id: UUID, task: Task<AutomaticReopenResult, Never>)?

    /// Connected, or not anymore.
    var onStateChange: (() -> Void)?
    /// `terminals` is ready, and `connect` has not returned yet.
    var onConnect: (() -> Void)?
    /// Whenever `terminals` changes (open, exit, foreground program change, disconnect).
    var onTerminalsChange: (() -> Void)?
    /// What the service says of one terminal. `terminals` already counts on it.
    var onNotice: ((ServiceNotice) -> Void)?
    /// Whenever `handoffs` changes.
    var onHandoffsChange: (() -> Void)?
    /// Whenever `wires` changes.
    var onWiresChange: (() -> Void)?
    /// Whenever `groups` changes.
    var onGroupsChange: (() -> Void)?
    /// A group ended. `groups` already counts on it.
    var onGroupEnd: ((EndedGroup) -> Void)?
    /// Only one was left in a group without the one that the person had taken out, and so nothing is left of it. True when something had
    /// been said there.
    var onGroupUndone: ((UUID, Bool) -> Void)?
    /// An agent asked, and got nothing without a question. Already in `handoffRefusals`.
    var onHandoffRefused: ((HandoffRefusal) -> Void)?
    /// About a Codex that is not linked to its terminal.
    var onCodexNotice: ((CodexNotice) -> Void)?
    /// The service is gone. The terminals come back with the next one.
    var onLost: (() -> Void)?
    /// After `onLost`, there is another one.
    var onRecover: (() -> Void)?
    /// True when the terminals are on their way again, and false when they are not coming for now.
    var onWaiting: ((Bool) -> Void)?
    /// Runs when every `reopen` batch has ended.
    var onReopenIdle: (() -> Void)?

    init(
        environment: @escaping () -> WindowEnvironment, theme: @escaping () -> Theme, notices: NoticeBoard,
        questions: QuestionBoard
    ) {
        self.environment = environment
        self.theme = theme
        self.notices = notices
        self.questions = questions
        cuts.onCut = { [weak self] in self?.leaveOut($0) }
        cuts.onLastLeft = { [weak self] in
            guard let self else { return }
            undoneGroups.append(($0, groupsWithTalk.contains($0) || groups.active[$0]?.questions.isEmpty == false))
            if client != nil { tellUndoneGroups() }
        }
    }

    var client: NexoClient? {
        if case .connected(let client) = state { client } else { nil }
    }

    var isOfOtherVersion: Bool {
        if case .otherVersion = state { true } else { false }
    }

    /// The same, as a chat tells it.
    var chatLink: ChatLink {
        switch state {
        case .connected: .connected
        case .disconnected: .connecting
        case .otherVersion: .otherVersion
        case .noService, .ended: .noService
        }
    }

    var isReopening: Bool { reopenings > 0 }

    /// The client in use, or a new one. `nil` when it failed, now or before, and the reason is already on the canvas.
    func connect() async -> NexoClient? {
        switch state {
        case .connected(let client): return client
        case .noService, .otherVersion, .ended: return nil
        case .disconnected: break
        }
        if let attempt { return await attempt.value }
        let newAttempt = Task {
            defer { attempt = nil }
            return await tryConnecting()
        }
        attempt = newAttempt
        return await newAttempt.value
    }

    /// The person asked for another try.
    func retry() async {
        switch state {
        case .noService, .otherVersion: state = .disconnected
        case .connected, .disconnected, .ended: break
        }
        _ = await connect()
    }

    /// The terminals stay in the service.
    func close() {
        generation += 1
        listing = nil
        cancelAutomaticReopen()
        client?.close()
        if case .ended = state {} else { state = .disconnected }
        isRecovering = false
        terminals = []
        handoffs = []
        wires = WireLedger()
        groups = GroupLedger()
        onTerminalsChange?()
    }

    /// What the person said. The question leaves at once, and a yes is good for the text that was ready when it came.
    func answer(_ question: HandoffQuestion, allow: Bool) {
        guard let client, handoffs.contains(question) else { return }
        settle(question.id)
        client.post(.answerHandoff(question.id, allow: allow))
    }

    private func settle(_ id: UUID) { handoffs.removeAll { $0.id == id } }

    @MainActor
    private final class RestoreReply {
        var accepted = false
    }

    /// Retry through the same session listing as a fresh opening. Its events and reply must be applied in wire order.
    func restoreKept() async -> Bool {
        guard let client else { return false }
        beginReopen()
        defer { endReopen() }
        await waitForAutomaticReopen(cancelling: true)
        guard self.client === client, let project = openings.retrying else { return false }
        let request = openings.list, restoring = openings.restoring
        let restored = await Self.race(environment().timeout) {
            let reply = RestoreReply()
            _ = try? await client.request(request, as: Session.self, isCancellable: true) {
                @MainActor [weak self] session in
                guard let self, self.client === client, self.openings.retrying == project else { return }
                // An exit ahead of this reply already removed its terminal. The status of the previous
                // session only matters when no known terminal remains to verify the list against.
                let expected = restoring.intersection(self.terminals.filter { $0.project == project }.map(\.id))
                guard expected.isEmpty ? session.previous == .ok
                    : expected.isSubset(of: session.terminals.filter { $0.project == project }.map(\.id))
                else { return }
                reply.accepted = true
                self.terminals = session.terminals
                self.tell(session.stranded)
                self.onTerminalsChange?()
            }
            return reply.accepted
        }
        guard self.client === client, openings.retrying == project else { return false }
        guard restored == true else {
            lost()
            return false
        }
        return true
    }

    /// Fetches the current list of terminals from the service, if connected. A terminal whose folder came back gets a shell.
    /// One that is getting it in another folder goes first, or it could open in what came to the place of the old one.
    func refreshTerminals(while shouldRefresh: () -> Bool) async {
        guard let client else { return }
        while !Task.isCancelled, shouldRefresh(), self.client === client {
            if reopenings > 0 {
                await waitForShells()
                continue
            }
            // An event right behind the list is newer than it. Each shell also comes in an event of its own, and nobody has to
            // wait for the list to know of it.
            _ = try? await client.request(openings.list, as: Session.self, isCancellable: true) { @MainActor [weak self] session in
                guard let self, self.client === client else { return }
                self.terminals = session.terminals
                self.tell(session.stranded)
                self.onTerminalsChange?()
            }
            return
        }
    }

    /// Until every `reopen` ends, or the task is cancelled. The shells go on either way.
    private func waitForShells() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { waitingForShells[id] = continuation }
            }
        } onCancel: {
            // It gets its turn only after the one above is there. Whoever takes it out is the one that resumes it.
            Task { @MainActor in self.waitingForShells.removeValue(forKey: id)?.resume() }
        }
    }

    /// A new shell for each of these terminals, in this folder or not at all. The ones that fail stay as they are. The new
    /// state comes as an event, in order: the response may be read after the shell has exited again. `chosen` is the folder
    /// the person has just shown.
    ///
    /// Explicit choices take priority: any automatic batch is cancelled and its in-flight request finishes first. A concurrent
    /// `.list` cannot open a second shell because `ServiceCore` checks `process == nil` and `situation == .folderMissing` on
    /// its actor before calling `startShell`.
    func reopen(_ shells: [(id: TerminalID, folder: String)], chosen: String? = nil) async {
        guard !shells.isEmpty, let client else { return }
        beginReopen()
        defer { endReopen() }
        await waitForAutomaticReopen(cancelling: true)
        guard self.client === client, !Task.isCancelled else { return }
        await sendReopen(shells, chosen: chosen, on: client)
    }

    /// Automatic recovery for waiting shells. Yields to explicit choices and stops between requests if cancelled or
    /// disconnected.
    @discardableResult
    func reopenAutomatically(_ shells: [(id: TerminalID, folder: String)]) async -> AutomaticReopenResult {
        guard !Task.isCancelled, !shells.isEmpty, reopenings == 0, automaticReopen == nil, let client else {
            return .notStarted
        }
        let id = UUID()
        beginReopen()
        let task = Task<AutomaticReopenResult, Never> { [weak self] in
            defer {
                if let self {
                    if self.automaticReopen?.id == id { self.automaticReopen = nil }
                    self.endReopen()
                }
            }
            guard let self else { return .interrupted }
            return await self.sendReopen(shells, chosen: nil, on: client) ? .completed : .interrupted
        }
        automaticReopen = (id: id, task: task)
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Cancels any automatic reopen batch in progress. A request already sent still finishes normally.
    func cancelAutomaticReopen() {
        automaticReopen?.task.cancel()
    }

    private func waitForAutomaticReopen(cancelling: Bool) async {
        while let automatic = automaticReopen {
            if cancelling { automatic.task.cancel() }
            _ = await automatic.task.value
        }
    }

    private func beginReopen() {
        reopenings += 1
    }

    private func endReopen() {
        reopenings -= 1
        if reopenings == 0 {
            let waiting = waitingForShells
            waitingForShells = [:]
            waiting.values.forEach { $0.resume() }
            onReopenIdle?()
        }
    }

    /// Returns `true` when every shell in the batch was tried (including ones already live or refused by the service), and
    /// `false` when cancelled or disconnected with shells still remaining.
    @discardableResult
    private func sendReopen(
        _ shells: [(id: TerminalID, folder: String)], chosen: String?, on client: NexoClient
    ) async -> Bool {
        for shell in shells {
            guard !Task.isCancelled, self.client === client else { return false }
            // An earlier request may have already brought this shell back in its own folder.
            if terminals.first(where: { $0.id == shell.id })?.situation == .live { continue }
            let request = Request.reopen(shell.id, folder: shell.folder, isChosen: shell.folder == chosen)
            _ = try? await client.request(request, as: TerminalState.self)
        }
        return true
    }

    /// Goes out in the same turn as the change: a key typed next may make a program ask for the colors, and the
    /// service has to know the new ones by then.
    func sendTheme() {
        client?.post(.appearance(TerminalPalette.of(theme())))
    }

    /// A terminal that `client` has just opened. Only as the answer arrives: the next event may be about its end.
    func add(_ state: TerminalState, from client: NexoClient) {
        guard self.client === client, !terminals.contains(where: { $0.id == state.id }) else { return }
        terminals.append(state)
        onTerminalsChange?()
    }

    /// What the service said of one it already has, with nothing newer from it.
    func know(_ state: TerminalState) { update(.changed(state)) }

    /// The service says it does not have this one.
    func forget(_ id: TerminalID) {
        terminals.removeAll { $0.id == id }
        handoffs.removeAll { $0.terminal == id }
        wires.look(at: terminals)
        onTerminalsChange?()
    }

    // MARK: What the person cut

    /// The service did not have to be there: see `PendingCuts`.
    func cut(_ cut: Cut, within limit: Duration) async -> CutAnswer {
        if client == nil, listing != nil {
            // Nobody waits for the list to see it cut.
            owe(cut)
            return .done
        }
        return await cuts.make(cut, within: limit, client.map(Self.cutting))
    }

    /// The person was already told that they do not have this one. It counts from this very moment.
    func owe(_ cut: Cut) { cuts.owe(cut, (client ?? listing).map(Self.cutting)) }

    /// For what the person allows of this wire or group. It goes behind all that they cut, also when they did it with no service
    /// there and the next one is on its way. `nil` when that takes too long.
    func clientAfterCuts(of place: UUID, within limit: Duration) async -> NexoClient? {
        await Self.race(limit) { [self] in
            guard let client = isRecovering ? await connect() : client, await cuts.settle(place) else { return nil }
            return self.client === client ? client : nil
        } ?? nil
    }

    private static func cutting(on client: NexoClient) -> PendingCuts.Send {
        { cut in
            do {
                switch cut {
                case .wire(let id): _ = try await client.disconnect(wire: id)
                case .member(let terminal, let group):
                    if case .wouldEnd = try await client.leave(terminal, group: group) { return .wouldEnd }
                case .group(let id):
                    _ = try await client.dissolve(group: id)
                    // It may have ended by itself before, and then what was said in it is still there.
                    try await client.erase(group: id)
                }
                return .done
            } catch {
                return error as? NexoError == .channelClosed ? nil : .refused
            }
        }
    }

    private func tellUndoneGroups() {
        let all = undoneGroups
        undoneGroups = []
        for one in all { onGroupUndone?(one.id, one.withTalk) }
    }

    /// The service does not tell of what it had already ended.
    private func leaveOut(_ cut: Cut) {
        switch cut {
        case .wire(let id): wires.forget(id)
        case .group(let id): groups.forget(id)
        case .member(_, let group): if let live = groups.active[group]?.live { show(live) }
        }
    }

    /// What the service still has of what the person cut is not for the window.
    private func show(_ live: LiveWire) { if !cuts.isOwed(.wire(live.wire.id)) { wires.apply(live) } }

    private func show(_ live: LiveGroup) {
        if let shown = cuts.shown(live) { groups.apply(shown) } else { groups.forget(live.id) }
    }

    private func end(_ group: EndedGroup) {
        if cuts.isOwed(.group(group.id)) { groups.forget(group.id) } else { groups.end(group) }
        onGroupEnd?(group)
    }

    // MARK: Connecting

    /// With `mayReplace`, a service of another build with no shell open is replaced without a question. Only once: if the app
    /// was changed on the disk with this window open, every service it starts is of another build.
    private func tryConnecting(mayReplace: Bool = true) async -> NexoClient? {
        generation += 1
        earlyEvents = []
        listing = nil
        let generation = generation
        let openChannel = environment().connect
        let receive: @Sendable (ServiceNotice) async -> Void = { [weak self] notice in await self?.receive(notice, generation) }
        let theme = theme(), list = openings.list
        let cut: @MainActor @Sendable (NexoClient) async -> Bool = { [weak self, cuts] client in
            guard await cuts.confirm(Self.cutting(on: client)) else { return false }
            if let self, self.generation == generation { self.listing = client }
            return true
        }

        let found = await Self.withTimeout(environment().timeout) { [weak self] in
            while true {
                let client = NexoClient(channel: try await openChannel(), receive: receive)
                do {
                    let greeting = try await withTaskCancellationHandler {
                        try await Self.handshake(client, theme, list, cut)
                    } onCancel: {
                        client.close()
                    }
                    return (client, greeting)
                } catch NexoError.channelClosed {
                    // The service was exiting for lack of use. The next one will answer, and may not even be of the same
                    // version: what this one told does not count for it.
                    await self?.forgetEarlyEvents(of: generation)
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }

        guard generation == self.generation else {
            found?.0.close()
            return nil
        }
        listing = nil
        notices.dismiss(.reconnecting)
        guard let (client, greeting) = found else {
            onWaiting?(false)
            state = .noService
            notices.notify(.noService)
            return nil
        }
        switch greeting {
        case .otherVersion(let hello):
            onWaiting?(false)
            guard await replace(client, hello, mayReplace) else { return nil }
            onWaiting?(true)
            return await tryConnecting(mayReplace: false)
        case .session(let session):
            begin(session, client)
            if theme != self.theme() { sendTheme() }
            return client
        }
    }

    private func forgetEarlyEvents(of sourceGeneration: Int) {
        guard sourceGeneration == generation else { return }
        earlyEvents = []
        listing = nil
    }

    private func begin(_ session: Session, _ client: NexoClient) {
        state = .connected(client)
        // Of what the person cut while the list was on its way, and has no answer yet.
        cuts.askAgain(Self.cutting(on: client))
        terminals = session.terminals
        for event in earlyEvents {
            // Of a terminal that is not in the list, it came from a service that closed before answering.
            if case .changed(let state) = event, !terminals.contains(where: { $0.id == state.id }) { continue }
            update(event)
        }
        earlyEvents = []
        if session.previous == .newerVersion { keepsLayoutFiles = true }
        keepsPlaces = session.previous == .unreadable
        notices.dismiss(.noService)
        notices.dismiss(.otherVersion)
        if isRecovering { lastRecovery = .now }
        isRecovering = false
        tellWhatWasLost(session)
        tell(session.stranded)
        // Over the notices of what was lost, which stay, and before the canvas looks at who is still in each group.
        tellUndoneGroups()
        onTerminalsChange?()
        onConnect?()
        // It may have stopped right behind the list, and nobody was there yet to hear of it.
        Task { [weak self] in
            await client.waitUntilClosed()
            if let self, self.client === client { self.lost() }
        }
    }

    private func tellWhatWasLost(_ session: Session) {
        let before = terminalsBefore, alive = Dictionary(uniqueKeysWithValues: session.terminals.map { ($0.id, $0.pid) })
        terminalsBefore = []
        if before.contains(where: { old in alive[old.id].map { $0 != old.pid } == true }) { notices.notify(.serviceStopped) }
        let lost = max(session.lost, before.count { alive[$0.id] == nil })
        switch session.previous {
        case .newerVersion: notices.notify(.newerSession)
        case .unreadable: notices.notify(.unreadableSession)
        case .ok: if lost > 0 { notices.notify(.terminalsLost(lost)) }
        }
    }

    // MARK: Local branches

    func branchOverview(project: String) async throws -> BranchOverview? {
        switch try await branchRequest(.branchOverview(project: project), as: BranchOverviewReport.self, reading: true) {
        case .available(let overview): return overview
        case .unavailable: return nil
        }
    }

    func inspectBranchChange(_ plan: BranchChangePlan) async throws -> BranchChangeOutcome {
        try await branchRequest(.inspectBranchChange(plan: plan), as: BranchChangeOutcome.self, reading: true)
    }

    func changeBranch(_ plan: BranchChangePlan, allowRunningProgram: Bool = false) async throws -> BranchChangeOutcome {
        try await branchRequest(.changeBranch(plan: plan, allowRunningProgram: allowRunningProgram), as: BranchChangeOutcome.self)
    }

    func inspectBranchDeletion(_ request: BranchDeletionRequest) async throws -> BranchDeletionReport {
        try await branchRequest(.inspectBranchDeletion(request: request), as: BranchDeletionReport.self, reading: true)
    }

    func deleteBranch(_ ticket: UUID, allowUnintegrated: Bool = false) async throws -> BranchDeletionOutcome {
        try await branchRequest(.deleteBranch(ticket: ticket, allowUnintegrated: allowUnintegrated), as: BranchDeletionOutcome.self)
    }

    func undoBranchDeletion(_ ticket: UUID) async throws -> BranchChangeOutcome {
        try await branchRequest(.undoBranchDeletion(ticket: ticket), as: BranchChangeOutcome.self)
    }

    func removeWorktree(_ removal: UUID, deletingBranch deletion: UUID) async throws -> WorktreeBranchRemoval {
        try await branchRequest(.removeWorktreeAndBranch(removal: removal, deletion: deletion), as: WorktreeBranchRemoval.self)
    }

    func compareBranches(_ request: WorktreeCompareRequest) async throws -> WorktreeCompareReport {
        try await branchRequest(.compareWorktree(request), as: WorktreeCompareReport.self, reading: true)
    }

    func integrateBranches(_ plan: WorktreeIntegrationPlan) async throws -> IntegrationOutcome {
        try await branchRequest(.startIntegration(plan), as: IntegrationOutcome.self)
    }

    private func branchRequest<Value: Decodable & Sendable>(
        _ request: Request, as type: Value.Type, reading: Bool = false
    ) async throws -> Value {
        guard let client else { throw NexoError.serviceUnavailable }
        return try await client.request(request, as: type, isCancellable: reading)
    }

    // MARK: Removals that stopped halfway

    /// All that there are now. The notice of one that is not here anymore leaves.
    private func tell(_ all: [StrandedFolder]) {
        stranded = all
        notices.dismiss { if case .removalStopped(let folder) = $0 { !all.contains(folder) } else { false } }
        all.forEach(show)
    }

    /// One more, from a removal of now.
    func tell(_ folder: StrandedFolder) { tell(stranded.filter { $0.id != folder.id } + [folder]) }

    private func show(_ folder: StrandedFolder) {
        guard !seenFolders.contains(folder), !dismissedFolders.contains(folder.id), !notices.has(.removalStopped(folder)) else {
            return
        }
        notices.notify(.removalStopped(folder))
    }

    /// The person saw it. One that waits where Nexo put it is told again in the next window, and any other is over once the
    /// service says so. Until then it may come back: at once when the service did not do it, and with the list of the next
    /// service when there was none.
    func dismiss(_ folder: StrandedFolder) {
        notices.dismiss(.removalStopped(folder))
        if folder.state == .waiting { return seenFolders.append(folder) }
        guard dismissedFolders.insert(folder.id).inserted else { return }
        Task {
            if (try? await client?.request(.dismissStranded(folder.id), as: Done.self)) != nil { return }
            dismissedFolders.remove(folder.id)
            if client != nil, let now = stranded.first(where: { $0.id == folder.id }) { show(now) }
        }
    }

    private enum Greeting: Sendable {
        case session(Session)
        case otherVersion(HelloResponse)
    }

    /// Nothing else is asked of a service of another version, nor of one of another build with the same version. To end it,
    /// `OtherService` asks what its version understands.
    ///
    /// With the list, the service lets go the answers and the questions that waited for a window. What the person cut is over before that:
    /// `cut` is false when the service did not confirm it, and then this connection is of no use. With no list everything stays held,
    /// and the next connection tries again.
    private static func handshake(
        _ client: NexoClient, _ theme: Theme, _ list: Request, _ cut: @MainActor @Sendable (NexoClient) async -> Bool
    ) async throws -> Greeting {
        let hello = try await client.hello()
        guard client.otherProcess == nil, hello.version == protocolVersion else { return .otherVersion(hello) }
        _ = try await client.request(.appearance(TerminalPalette.of(theme)), as: Done.self)
        guard await cut(client) else {
            client.close()
            throw NexoError.channelClosed
        }
        return .session(try await client.request(list, as: Session.self))
    }

    // MARK: Service of another version

    enum UpgradeService {
        case unavailable, replaced, stopped
    }

    /// A service holds the lock needed for an upgrade. Ask only for its greeting, without launching a new one.
    func replaceBeforeOpening(within limit: Duration, onOtherVersion: @MainActor () async -> Bool) async -> UpgradeService {
        let connect = environment().connectIfRunning ?? environment().connect
        generation += 1
        let generation = generation
        state = .otherVersion
        let receive: @Sendable (ServiceNotice) async -> Void = { [weak self] notice in await self?.receive(notice, generation) }
        let result = await Self.race(limit, environment().silenceClock) { () -> (NexoClient, HelloResponse)? in
            guard let channel = try? await connect() else { return nil }
            let client = NexoClient(channel: channel, receive: receive)
            return await withTaskCancellationHandler {
                guard let hello = try? await client.hello(), !Task.isCancelled else {
                    client.close()
                    return nil
                }
                return (client, hello)
            } onCancel: {
                client.close()
            }
        }
        let found = result ?? nil
        guard generation == self.generation else {
            found?.0.close()
            return .stopped
        }
        guard let (client, hello) = found else {
            state = .disconnected
            return .unavailable
        }
        // Another window may have finished the upgrade in the meantime.
        if client.otherProcess == nil, hello.version == protocolVersion {
            client.close()
            state = .disconnected
            return .replaced
        }
        guard await onOtherVersion(), generation == self.generation else {
            client.close()
            return .stopped
        }
        return await replace(client, hello, true, reconnect: connect) ? .replaced : .stopped
    }

    func retryOpening() {
        state = .disconnected
        notices.dismiss(.otherVersion)
    }

    /// Ends it, if the person agrees. True when the next connection finds one of this version.
    private func replace(
        _ client: NexoClient, _ hello: HelloResponse, _ mayReplace: Bool,
        reconnect: (@Sendable () async throws -> Channel)? = nil
    ) async -> Bool {
        state = .otherVersion
        let service: any OtherService
        var known: HelloResponse? = hello
        if let process = client.otherProcess, hello.version >= firstVersionCheckingPeers {
            let environment = environment()
            service = ProtectedService(
                process, version: hello.version, connect: reconnect ?? environment.connect, runningShells: environment.runningShells
            ) { [weak self] in self?.otherServiceLeft() }
            // It closes this connection after a while, and that says nothing about the service.
            generation += 1
            client.close()
            known = nil
        } else {
            service = LegacyService(client: client, version: hello.version)
        }
        defer { service.close() }
        let generation = generation
        let ended = await askToEnd(service, known, mayReplace)
        guard let ended, generation == self.generation else { return false }
        state = ended ? .disconnected : .noService
        if !ended { notices.notify(.otherVersion) }
        return ended
    }

    /// `found` is what is open in the service, when it has just said it. `nil` when the app is leaving instead, and false when
    /// the service does not answer.
    private func askToEnd(_ service: any OtherService, _ found: HelloResponse?, _ mayReplace: Bool) async -> Bool? {
        let generation = generation, limit = environment().versionSwitchTimeout
        var known = found, mayReplace = mayReplace
        // The person agreed to end what is in `known`.
        var agreed = false
        // Nothing here repeats by itself: what sends it back to the start also takes the agreement away.
        while true {
            if known == nil {
                let list = await Self.race(limit) { await Self.list(service) }
                // The window left meanwhile, and nobody would answer a question.
                guard generation == self.generation else { return nil }
                switch list {
                case .success(let answer): known = answer
                case .failure(.channelClosed): return true
                case .failure, nil: return false
                }
            }
            guard let current = known else { return false }
            if !agreed, !(current.terminals.isEmpty && mayReplace) {
                switch await askAboutOtherVersion(.otherVersion(current, home: environment().home)) {
                case nil: return nil
                case 0:
                    environment().quit()
                    return nil
                default: agreed = true
                }
            }
            // Ending cannot be taken back, so nothing asks for it after the window left or the time was over. The question
            // takes as long as the person does, also the one about the full disk, and has no part in that time.
            guard generation == self.generation else { return nil }
            let deadline = ContinuousClock.now + limit
            let result = await Self.race(limit) {
                await service.end(current.terminals, before: deadline) { self.generation == generation }
            }
            guard generation == self.generation else { return nil }
            switch result {
            case .gone: return true
            case .changed(let latest):
                // Even if nothing is open by then, only the person starts it again.
                known = latest
                agreed = false
                mayReplace = false
            case .notSaved:
                let answer = await askAboutOtherVersion(.otherVersionNotSaved)
                // As above: the window may leave right behind the answer.
                guard let answer, generation == self.generation else { return nil }
                agreed = answer == 1
                // Going back takes the agreement away, and then only the person starts it again, even with no shell open.
                mayReplace = false
            case .kept, nil: return false
            }
        }
    }

    private static func list(_ service: any OtherService) async -> Result<HelloResponse, NexoError> {
        do throws(NexoError) { return .success(try await service.hello()) } catch { return .failure(error) }
    }

    /// There is nothing to ask anymore: going on finds that out, and the next one of this version.
    private func otherServiceLeft() {
        if isAskingAboutOtherVersion { questions.answer(1) }
    }

    private func askAboutOtherVersion(_ content: DialogContent) async -> Int? {
        isAskingAboutOtherVersion = true
        defer { isAskingAboutOtherVersion = false }
        return await questions.ask(content)
    }

    // MARK: What arrives

    private func receive(_ notice: ServiceNotice, _ sourceGeneration: Int) {
        guard sourceGeneration == generation else { return }
        // What a service of another version tells is of terminals this window does not have.
        if isOfOtherVersion, case .event = notice { return }
        if case .disconnected = notice, isAskingAboutOtherVersion { return otherServiceLeft() }
        guard client != nil else {
            // It may come before the version of the service is known, or right behind the list.
            if case .event(let event) = notice { earlyEvents.append(event) }
            return
        }
        switch notice {
        case .disconnected: return lost()
        case .event(let event): update(event)
        case .snapshot, .output: break
        }
        onNotice?(notice)
    }

    private func update(_ event: Event) {
        switch event {
        case .changed(let state):
            if let i = terminals.firstIndex(where: { $0.id == state.id }) {
                terminals[i] = state
            } else {
                terminals.append(state)
            }
            wires.look(at: terminals)
            onTerminalsChange?()
        case .ended(let id): forget(id)
        case .storage(let saved): saved ? notices.dismiss(.textNotSaved) : notices.notify(.textNotSaved)
        case .textRemoval(let done): done ? notices.dismiss(.textNotRemoved) : notices.notify(.textNotRemoved)
        case .replacementRefused: break
        case .handoffAsked(let question): if !handoffs.contains(where: { $0.id == question.id }) { handoffs.append(question) }
        case .handoffSettled(let id): settle(id)
        case .handoffRefused(let refusal):
            handoffRefusals[refusal.to] = (refusal, .now)
            onHandoffRefused?(refusal)
        case .codex(let notice): onCodexNotice?(notice)
        case .wire(let live): show(live)
        case .wireEnded(let id, let reason): wires.end(id, reason, among: terminals)
        case .wireQuestion(let question): wires.apply(question)
        case .group(let live): show(live)
        case .groupEnded(let group): end(group)
        case .groupErased(let id): groups.forget(id)
        case .groupQuestion(let question): groups.apply(question)
        // Whoever shows a chat hears of it in `onNotice`.
        case .chatUpdate: break
        }
    }

    // MARK: Losing the service

    /// The service is gone. Does nothing the second time.
    func lost() {
        guard case .connected(let client) = state else { return }
        client.close()
        state = .disconnected
        terminalsBefore = terminals
        groupsWithTalk = Set(groups.active.filter { !$0.value.questions.isEmpty }.keys)
        terminals = []
        handoffs = []
        wires = WireLedger()
        groups = GroupLedger()
        onTerminalsChange?()
        onWaiting?(false)
        if !isEnding { recover() }
    }

    /// Looks for the next service, which brings the terminals of all the projects back.
    private func recover() {
        let interruptedRestore = openings.retrying != nil
        openings.interrupted()
        onLost?()
        notices.dismiss {
            switch $0 {
            case .serviceStopped, .textNotSaved, .textNotRemoved, .folderMissing, .shellFailedToReopen: true
            default: false
            }
        }
        isRecovering = true
        if interruptedRestore || lastRecovery.map({ ContinuousClock.now - $0 < environment().relapse }) == true {
            state = .noService
            return notices.notify(.noService)
        }
        notices.notify(.reconnecting)
        Task { if await connect() != nil { onRecover?() } }
    }

    // MARK: Ending the service

    typealias EndRequest = @MainActor (NexoClient, _ deadline: ContinuousClock.Instant) async throws -> QuitResult

    /// The shells of every project, and the service with them.
    func end(
        within limit: Duration, reconnecting: Bool = true, clock: any Clock<Duration> = ContinuousClock(),
        _ request: @escaping EndRequest
    ) async -> QuitFlow.EndResult {
        if case .noService = state { return .noService }
        if case .ended = state { return .ended }
        isEnding = true
        // Taken before the race starts, so that the service gives up first.
        let deadline = ContinuousClock.now + limit
        let result = await Self.race(limit, clock) { await self.requestEnd(request, deadline, reconnecting: reconnecting) } ?? .silent
        if result == .ended {
            generation += 1
            cancelAutomaticReopen()
            client?.close()
            state = .ended
            terminals = []
            handoffs = []
            wires = WireLedger()
            groups = GroupLedger()
            onTerminalsChange?()
            return .ended
        }
        isEnding = false
        if case .disconnected = state, attempt == nil { recover() }
        return result
    }

    private func requestEnd(_ request: EndRequest, _ deadline: ContinuousClock.Instant, reconnecting: Bool) async -> QuitFlow.EndResult {
        while !Task.isCancelled {
            if !reconnecting, client == nil { return .noService }
            guard let client = await connect() else { return isOfOtherVersion ? .noService : .silent }
            // Meanwhile the person may have been told that it did not answer, and stayed.
            if Task.isCancelled { break }
            do {
                switch try await request(client, deadline) {
                case .ended: return .ended
                case .busy(let programs, let chats): return .busy(programs, chats: chats)
                }
            } catch NexoError.storageFailed {
                return .notSaved
            } catch NexoError.chatNotSaved {
                return .chatNotSaved
            } catch NexoError.channelClosed, NexoError.serviceUnavailable {
                // It stopped by itself. The next one brings the terminals back, and is the one to end.
                if self.client === client { lost() }
                if !reconnecting { return .silent }
            } catch {
                return .silent
            }
        }
        return .silent
    }

    // MARK: Waiting

    /// `nil` when the time is over. The work is told to stop, and nobody waits for it.
    static func race<R: Sendable>(
        _ limit: Duration, _ clock: any Clock<Duration> = ContinuousClock(), _ work: @escaping @MainActor () async -> R
    ) async -> R? {
        let race = Race<R>()
        return await withCheckedContinuation { continuation in
            race.continuation = continuation
            let work = Task { race.finish(await work()) }
            race.timer = Task {
                try? await clock.sleep(for: limit)
                work.cancel()
                race.finish(nil)
            }
        }
    }

    @MainActor
    private final class Race<R: Sendable> {
        var continuation: CheckedContinuation<R?, Never>?
        var timer: Task<Void, Never>?

        func finish(_ result: R?) {
            continuation?.resume(returning: result)
            continuation = nil
            timer?.cancel()
        }
    }

    private static func withTimeout<R: Sendable>(
        _ timeout: Duration, _ work: @escaping @Sendable () async throws -> R
    ) async -> R? {
        await withTaskGroup(of: R?.self) { group in
            group.addTask { try? await work() }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
