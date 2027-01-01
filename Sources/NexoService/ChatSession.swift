import Foundation
import NexoChat
import NexoChatStorage
import NexoProcess
import NexoProtocol
import Synchronization

/// What the service keeps of the CLI of a chat, in a file of its own. Without it, nothing proves which account has the session.
struct ChatSessionFile: Codable, Equatable, Sendable {
    /// Written before the first byte of a message goes out. It says that the CLI may have it, and never that it does.
    struct Attempt: Codable, Equatable, Sendable {
        let turnID: UUID
        let messageID: UUID
        let connectionID: UUID
    }

    /// The same, of the last answer to a question.
    struct Reply: Codable, Equatable, Sendable {
        let turnID: UUID
        let questionID: UUID
        let optionID: String
    }

    /// `Worktree.identity`. `nil` for the folder of the project, and for a chat without one.
    var worktree: String?
    var binding: ChatAccountBinding?
    var desired: ChatSelection?
    var attempt: Attempt?
    var reply: Reply?
    var context: ChatContextDesk.Saved?
    /// `nil` when nothing was ever chosen.
    var options: ChatSessionOptions?
}

/// A window, as the chats see it. What is sent after it left goes nowhere.
final class ChatWindow: Sendable {
    let send: @Sendable (Frame) -> Void
    /// What the other side has not taken yet.
    let queuedBytes: @Sendable () -> Int
    private let closed = Mutex(false)

    init(send: @escaping @Sendable (Frame) -> Void, queuedBytes: @escaping @Sendable () -> Int) {
        self.send = send
        self.queuedBytes = queuedBytes
    }

    func close() { closed.withLock { $0 = true } }
    var isOpen: Bool { !closed.withLock { $0 } }

    func answer(_ reply: ChatReply, _ n: Int) {
        if let frame = Self.frame(reply, n) ?? Self.frame(.refused(.tooLarge), n) { send(frame) }
    }

    /// `nil` when it is more than the window takes.
    static func frame(_ reply: ChatReply, _ n: Int) -> Frame? {
        guard let frame = try? Message.encode(Result<ChatReply, NexoError>.success(reply), n: n),
              frame.body.count <= Frame.serviceToWindowLimit else { return nil }
        return frame
    }
}

struct ChatTiming: Sendable {
    /// For the CLI to open and to confirm what the person chose.
    var opening = Duration.seconds(30)
    /// Between something new and the disk, when it is not something that has to be there at once.
    var save = Duration.seconds(1)
    var retry = Duration.seconds(10)
    /// For the CLI to confirm a stop. After this its process ends, and the turn stays unknown.
    var interruption = Duration.seconds(10)
    /// The same, with the little time that the service has when it leaves.
    var lastInterruption = Duration.milliseconds(700)
    /// For the CLI to end a compaction. After this its process ends, and nobody knows if it did it.
    var compaction = Duration.seconds(600)
    /// For a CLI that takes only one turn to say how full its window is, after it.
    var contextReading = Duration.seconds(3)
    /// For the CLI to tell what it knows of a turn.
    var probe = Duration.seconds(10)
    /// Of a CLI that takes more than one turn, or that was resumed.
    var idle = Duration.seconds(120)
    /// For a process that was told to end. The keeper has 9 s for it.
    var ending = Duration.seconds(12)
    /// The same, with the little time that the service has when it leaves.
    var lastEnding = Duration.milliseconds(1500)
    /// A window with more than this to read gets nothing else of the chats until it asks again.
    var windowBacklog = 2 << 20
    /// Of one update. More than this would end the connection of the window.
    var updateBytes = Frame.serviceToWindowLimit
    /// Of what a CLI said and nobody read yet.
    var processBacklog = 64 << 20
    /// Of the text in one page.
    var pageBytes = 2 << 20
}

/// Tells, from any thread, what the chats are up to. It is the one that says which are working: who ends the service, and who takes
/// a worktree away, looks here and closes the door in the same turn.
final class ChatGauge: Sendable {
    struct Live: Equatable, Sendable {
        let chat: RunningChat
        /// `Worktree.identity`, as in `ChatSessionFile`.
        let worktree: String?
    }

    /// A worktree that may leave.
    struct Place: Hashable, Sendable {
        /// `nil` when nobody could tell which one it is.
        let worktree: String?
        let folder: String

        func has(worktree: String?, folder: String) -> Bool {
            worktree != nil && worktree == self.worktree || FolderPlace.writtenRest(of: folder, in: self.folder) != nil
        }
    }

    enum Start {
        case started
        /// The service is leaving.
        case closed
        /// Its worktree is.
        case placeLeaving
    }

    private struct State {
        var live: [ChatKey: Live] = [:]
        var occupied: Set<ChatKey> = []
        var connected: Set<ChatKey> = []
        var requests = 0
        var turns = 0
        var isClosed = false
        /// A worktree may be asked to leave twice at the same time.
        var leaving: [Place: Int] = [:]
        var tell: (@Sendable () -> Void)?

        func isLeaving(_ worktree: String?, _ folder: String) -> Bool { leaving.keys.contains { $0.has(worktree: worktree, folder: folder) } }
    }

    private let state = Mutex(State())

    func onTurn(_ tell: @escaping @Sendable () -> Void) { state.withLock { $0.tell = tell } }

    func set(_ chat: ChatKey, live: Live?, isOccupied: Bool, isConnected: Bool) {
        let tell = state.withLock { state in
            let isChange = (state.live[chat] == nil) != (live == nil)
            if isChange { state.turns += 1 }
            state.live[chat] = live
            if isOccupied { state.occupied.insert(chat) } else { state.occupied.remove(chat) }
            if isConnected { state.connected.insert(chat) } else { state.connected.remove(chat) }
            return isChange ? state.tell : nil
        }
        tell?()
    }

    /// Before a new turn goes to the disk. What is refused never was.
    func start(_ chat: ChatKey, _ live: Live) -> Start {
        let (start, tell): (Start, (@Sendable () -> Void)?) = state.withLock { state in
            if state.isClosed { return (.closed, nil) }
            if state.isLeaving(live.worktree, live.chat.folder) { return (.placeLeaving, nil) }
            let isChange = state.live[chat] == nil
            if isChange { state.turns += 1 }
            state.live[chat] = live
            return (.started, isChange ? state.tell : nil)
        }
        tell?()
        return start
    }

    /// One that started and could not go to the disk never was.
    func takeBack(_ chat: ChatKey) {
        let tell = state.withLock { state in
            guard state.live.removeValue(forKey: chat) != nil else { return nil as (@Sendable () -> Void)? }
            state.turns -= 1
            return state.tell
        }
        tell?()
    }

    /// No turn starts after this. Nothing closes when one of them is working and was not `seen`.
    func close(seen: Set<RunningChat.Identity>) -> Bool {
        state.withLock { state in
            guard state.live.values.allSatisfy({ seen.contains($0.chat.identity) }) else { return false }
            state.isClosed = true
            return true
        }
    }

    /// The service is leaving, whatever is going on.
    func close() { state.withLock { $0.isClosed = true } }

    /// The last look before a process that only answers a question. `place` is where it runs, when it is of some chat.
    func mayAsk(in place: (worktree: String?, folder: String)?) -> Bool {
        state.withLock { state in !state.isClosed && place.map { !state.isLeaving($0.worktree, $0.folder) } ?? true }
    }

    func startLeaving(_ place: Place) { state.withLock { $0.leaving[place, default: 0] += 1 } }
    func endLeaving(_ place: Place) {
        state.withLock { state in state.leaving[place] = state.leaving[place].flatMap { $0 > 1 ? $0 - 1 : nil } }
    }
    func isLeaving(worktree: String?, folder: String) -> Bool { state.withLock { $0.isLeaving(worktree, folder) } }

    func startRequest() { state.withLock { $0.requests += 1 } }
    func endRequest() { state.withLock { $0.requests -= 1 } }

    /// With a process of a CLI.
    var connected: Set<ChatKey> { state.withLock { $0.connected } }
    /// Always in the same order.
    var live: [Live] {
        state.withLock { Array($0.live.values) }.sorted {
            ($0.chat.title, $0.chat.identity.chat.id.uuidString) < ($1.chat.title, $1.chat.identity.chat.id.uuidString)
        }
    }
    /// Goes up each time that one starts working or ends, so that whoever looks from time to time misses none.
    var turns: Int { state.withLock { $0.turns } }
    /// Something is going on that the end of the service would cut.
    var isBusy: Bool { state.withLock { !$0.live.isEmpty || !$0.occupied.isEmpty || $0.requests > 0 } }
}

struct ChatEnvironment: Sendable {
    /// Of this life of the service.
    let epoch: UUID
    let profiles: ChatProfiles
    let places: ChatPlaces
    let runtime: any ChatRuntime
    let timing: ChatTiming
    let now: @Sendable () -> Date
    let gauge: ChatGauge
    /// False when every process that may be open is busy with another chat.
    let makeRoom: @Sendable (ChatKey) async -> Bool

    var store: ChatStore { profiles.chats }
}

/// One chat: its conversation, who is looking at it and, while there is something to do, the process of its CLI.
///
/// What goes to the CLI is on the disk before. After a doubt, nothing is sent again by itself.
actor ChatSession {
    nonisolated let key: ChatKey
    private let environment: ChatEnvironment

    private var conversation: ChatConversation
    private var file: ChatSessionFile
    private let recovery: ChatRecovery
    private var draft: ChatDraft?
    private var draftRevision = UUID()
    /// What is in `saved` goes to the disk with the file of the session.
    private var context: ChatContextDesk {
        didSet {
            guard context.saved != oldValue.saved else { return }
            // As in a file that never had anything of it.
            file.context = context.saved == ChatContextDesk.Saved() ? nil : context.saved
            hasUnsavedFile = true
        }
    }
    /// Of the next session.
    private var options: ChatSessionOptions
    /// The servers that the CLI already had with the same name, the last time that it tried to open.
    private var takenNames: Set<String> = []
    /// A connection is opening for it, and nothing else.
    private var compactionOpening: UUID?

    private var revision: UInt64 = 0
    private var windows: [ChatWindow] = []
    private var live: [ChatDTO.LiveText] = []
    private var questions: [(request: ChatPermissionRequest, answer: String?)] = []
    /// Of this life of the service, for an answer that is repeated.
    private var settled: [(id: UUID, option: String?, outcome: ChatPermissionRequest.Resolution)] = []

    private let selection: ChatSelectionController
    private var choice: ChatSelectionResult
    /// What the CLI said its model is.
    private var confirmedModel: String?
    private var knownCapabilities: ChatDTO.Capabilities?

    private var connection: Connection?
    /// Ended, and its process may still be alive. Never two at the same time for a chat.
    private var leaving: Connection?
    private var departures: [CheckedContinuation<Void, Never>] = []
    /// The last process that left took all of its own with it, and the system said so.
    private var didAllLeave = true
    /// Wait for the turn to end, or for the CLI to say that it does not stop.
    private var endings: [CheckedContinuation<Void, Never>] = []
    /// Of the connection that is open. One may go on after the answer of its turn is over.
    private var workingChildren: Set<UUID> = []
    /// A request that waits for something else is not over.
    private var isOccupied = false { didSet { tellGauge() } }
    /// The turn that the person asked to stop.
    private var stopping: UUID?
    private var turnOfSelection: UUID?
    private var isEnded = false
    /// The person left without saving, and the disk keeps what it already had.
    private var leavesDisk = false
    /// The person deleted it.
    private var isGone = false

    private var hasUnsavedConversation = false { didSet { tellGauge() } }
    private var hasUnsavedFile = false { didSet { tellGauge() } }
    /// Something came back to it. What the window writes is on the disk before it is here.
    private var hasUnsavedDraft = false { didSet { tellGauge() } }
    private var isStorageFailing = false
    private var saving: Task<Void, Never>?

    private final class Connection {
        enum Delivery {
            case none
            /// Not one byte went to the process.
            case waiting(write: UInt64)
            /// Some of it did, or may have.
            case sent
        }

        let id: UUID
        let plan: Plan
        let choice: UUID
        let transport: any ChatTransport
        var adapter: ChatAdapter
        var isOpen = true
        var isReady = false
        var isBroken = false
        var turns = 0
        /// The last one that was given to it.
        var turn: UUID?
        /// The same, of a compaction that the person asked for.
        var compaction: UUID?
        var hasEndedTurn = false
        /// The turn is over, and the CLI was asked how much of the window it left.
        var isMeasuring = false
        var delivery = Delivery.none
        var outgoing: [(id: UInt64, json: Data)] = []
        var inFlight: UInt64?
        var lastWrite: UInt64 = 0
        var opening: CheckedContinuation<ChatCLISelectionReply, Never>?
        var expected: ChatCLISelection
        var probing: CheckedContinuation<Void, Never>?
        var timer: Task<Void, Never>?

        init(id: UUID, plan: Plan, choice: UUID, transport: any ChatTransport, adapter: ChatAdapter, expected: ChatCLISelection) {
            self.id = id
            self.plan = plan
            self.choice = choice
            self.transport = transport
            self.adapter = adapter
            self.expected = expected
        }
    }

    /// All that a connection needs, checked before anything is saved.
    fileprivate struct Plan: Sendable {
        let profile: ChatLaunchProfile
        let installation: ChatInstallation
        let evidence: ChatControlEvidence
        let folder: ChatFolder
        let catalog: ChatCatalogResult
        let tools: ChatSessionTools
    }

    // MARK: Opening

    private init(
        key: ChatKey, environment: ChatEnvironment, conversation: ChatConversation, file: ChatSessionFile, context: ChatContextDesk,
        draft: ChatDraft?, recovery: ChatRecovery, isSaved: Bool, isFileSaved: Bool, isDraftSaved: Bool
    ) {
        self.key = key
        self.environment = environment
        self.conversation = conversation
        self.file = file
        self.context = context
        options = file.options ?? ChatSessionOptions()
        self.draft = draft
        self.recovery = recovery
        let account = conversation.record.providerAccountId
        // A chat that came from the copy of before has no account: the person chooses again.
        let desired = file.desired.flatMap { Self.name($0.accountID) == account ? $0 : nil }
        selection = ChatSelectionController(desired: desired, timeout: environment.timing.opening)
        choice = ChatSelectionResult()
        let isAllSaved = isSaved && isFileSaved && isDraftSaved
        hasUnsavedConversation = !isSaved
        hasUnsavedFile = !isFileSaved
        hasUnsavedDraft = !isDraftSaved
        isStorageFailing = !isAllSaved
        face = Mutex(Face(summary: conversation.record.summary(isActive: false), isBusy: !isAllSaved))
    }

    /// From the disk, where nothing is going on anymore: whoever had those turns is gone.
    static func read(_ key: ChatKey, in environment: ChatEnvironment) -> Result<ChatSession, ChatDTO.Refusal> {
        let store = environment.store
        switch store.read(key.id, in: key.workspace) {
        case .missing: return .failure(.unknownChat)
        case .damaged: return .failure(.damaged)
        case .unreadable: return .failure(.unreadable)
        case .newerVersion: return .failure(.newerVersion)
        case .loaded(var conversation, let recovery):
            var file: ChatSessionFile, isFileCurrent: Bool
            switch store.readSession(ChatSessionFile.self, of: key.id, in: key.workspace) {
            case .current(let found):
                file = found
                isFileCurrent = true
            case .unreadable: return .failure(.unreadable)
            case .newerVersion: return .failure(.newerVersion)
            case .missing, .damaged, .partial, .recovered:
                file = ChatSessionFile()
                isFileCurrent = false
            }
            let before = conversation, last = conversation.activeTurn
            do {
                try conversation.endAbandonedTurns(at: environment.now())
                // The attempt is always written first. Without it, this message never left Nexo.
                if let last, last.state == .submitted, isFileCurrent, recovery.isComplete, file.attempt?.turnID != last.id,
                   var turn = conversation.turns.last(where: { $0.id == last.id })?.turn {
                    try turn.transition(to: .failed, reason: .processExited)
                    try conversation.apply(.turnChanged(turn), at: environment.now())
                }
            } catch {
                return .failure(.damaged)
            }
            let isChanged = conversation != before
            var isSaved = true
            if isChanged { isSaved = (try? store.save(&conversation)) != nil }
            var context = ChatContextDesk(file.context, marks: conversation.compactions, at: environment.now())
            let found = store.readDraft(of: conversation)
            var draft = found.value, isDraftSaved = true
            if let waiting = context.waiting {
                // The compaction went with the service, and the message was not sent: it is in the field again, before the draft.
                if !conversation.hasMessage(waiting.id) {
                    switch found {
                    case .unreadable: return .failure(.unreadable)
                    case .newerVersion: return .failure(.newerVersion)
                    default: break
                    }
                    let message = waiting.recovered(of: key.id)
                    let joined = draft.map { $0.id == waiting.id ? message : message.followed(by: $0) } ?? message
                    // Without room for both it goes on waiting, until the person makes some.
                    if joined.isValid {
                        draft = joined
                        isDraftSaved = (try? store.save(joined, of: conversation)) != nil
                        context.takeWaiting()
                    }
                } else {
                    context.takeWaiting()
                }
            }
            var isFileSaved = true
            if let saved = file.context, context.saved != saved {
                file.context = context.saved
                // Never before the draft: until then only this file has the message.
                isFileSaved = isDraftSaved && (try? store.save(session: file, of: conversation.record)) != nil
            }
            let session = ChatSession(
                key: key, environment: environment, conversation: conversation, file: file, context: context, draft: draft,
                recovery: recovery, isSaved: isSaved, isFileSaved: isFileSaved, isDraftSaved: isDraftSaved
            )
            if !(isSaved && isFileSaved && isDraftSaved) { Task { await session.tryAgainToSave() } }
            return .success(session)
        }
    }

    /// The chat knows from the start that the disk refused. A request may have saved it, or asked for this, before.
    private func tryAgainToSave() {
        guard hasUnsaved, saving == nil, !isEnded else { return }
        saveLater(environment.timing.retry)
    }

    /// What can be asked from outside without waiting for the chat.
    private struct Face {
        var summary: ChatDTO.Summary
        var isBusy = false
        var windows: [ChatWindow] = []
    }

    private nonisolated let face: Mutex<Face>

    nonisolated var summary: ChatDTO.Summary { face.withLock { $0.summary } }
    /// Nobody looks at it, and nothing would be lost without it here.
    nonisolated var isDisposable: Bool { face.withLock { !$0.isBusy && !$0.windows.contains(where: \.isOpen) } }

    /// Nothing may be taken from it without the person knowing.
    private var isWorking: Bool { conversation.activeTurn != nil || !workingChildren.isEmpty || context.isActive }
    private var hasUnsaved: Bool { hasUnsavedConversation || hasUnsavedFile || hasUnsavedDraft }

    private var working: ChatGauge.Live? { isWorking ? live(with: context) : nil }

    /// Also of a compaction that did not start yet.
    private func live(with context: ChatContextDesk) -> ChatGauge.Live {
        let record = conversation.record, isAsking = questions.contains { $0.answer == nil }
        let compaction = conversation.activeTurn == nil ? context.activeID : nil
        return ChatGauge.Live(
            chat: RunningChat(
                identity: .init(chat: key.dto, instance: environment.epoch, turn: compaction ?? conversation.turns.last?.id),
                provider: record.provider.dto, title: record.title, folder: record.worktreePath,
                activity: compaction != nil ? .working : conversation.activeTurn == nil ? .subagents : isAsking ? .waiting : .working
            ),
            worktree: file.worktree
        )
    }

    private func tellGauge() {
        let isActive = isWorking
        let isConnected = connection != nil || leaving != nil
        let isBusy = isActive || isOccupied || hasUnsaved || isConnected
        face.withLock { [summary = conversation.record.summary(isActive: isActive), windows] in
            $0 = Face(summary: summary, isBusy: isBusy, windows: windows)
        }
        // An open process with nothing to do is no reason for the service to stay, nor is a disk that refuses.
        environment.gauge.set(key, live: working, isOccupied: isOccupied, isConnected: isConnected)
    }

    // MARK: Windows

    /// Answers by itself. Between the state and the first update that follows, nothing gets in.
    func attach(_ window: ChatWindow, _ n: Int) async {
        await readCapabilities()
        choice = await selection.snapshot()
        // It may have left meanwhile.
        guard window.isOpen else { return }
        guard !isGone else { return window.answer(.refused(.unknownChat), n) }
        var entries = ChatDTO.Limits.pageEntries
        while true {
            if let frame = ChatWindow.frame(.snapshot(snapshot(entries: entries)), n) {
                windows.removeAll { $0 === window || !$0.isOpen }
                windows.append(window)
                tellGauge()
                return window.send(frame)
            }
            guard entries > 1 else { return window.answer(.refused(.tooLarge), n) }
            entries /= 2
        }
    }

    func detach(_ window: ChatWindow) -> ChatReply {
        windows.removeAll { $0 === window }
        tellGauge()
        return .done
    }

    private func snapshot(entries: Int) -> ChatDTO.Snapshot {
        ChatDTO.Snapshot(
            epoch: environment.epoch, revision: revision, summary: conversation.record.summary(isActive: isWorking),
            page: page(before: nil, limit: entries, of: mainEntries), turn: conversation.turns.last.map(describe), live: live,
            questions: questions.map { $0.request.dto(answer: $0.answer) },
            draft: ChatDTO.DraftState(revision: draftRevision, draft: draft?.dto), selection: choice.dto(model: confirmedModel),
            capabilities: capabilities, connection: state, continuity: continuity, isStorageFailing: isStorageFailing,
            recovery: recovery.isComplete
                ? nil : ChatDTO.Recovery(usedPrevious: recovery.usedPrevious, lostTurns: recovery.lostTurns.count + recovery.missingTurns),
            context: contextState
        )
    }

    private func describe(_ turn: ChatConversation.Turn) -> ChatDTO.Turn { turn.dto(isStopping: stopping == turn.id) }

    /// What the person sees first, and the subagents, each with a page of its own.
    private var mainEntries: [PageItem] {
        let children = conversation.turns.flatMap(\.entries).filter { if case .subagent = $0.item { true } else { false } }
        return ((conversation.entries() + children).map(PageItem.entry) + conversation.compactions.map(PageItem.mark))
            .sorted { $0.sequence < $1.sequence }
    }

    /// The marks are of no turn, and come between the entries.
    private enum PageItem {
        case entry(ChatConversation.Entry)
        case mark(ChatConversation.CompactionMark)

        var sequence: UInt64 {
            switch self {
            case .entry(let entry): entry.sequence
            case .mark(let mark): mark.sequence
            }
        }

        var textBytes: Int { if case .entry(let entry) = self { entry.textBytes } else { 0 } }
        var turnID: UUID? { if case .entry(let entry) = self { entry.turnID } else { nil } }

        var dto: ChatDTO.Entry {
            switch self {
            case .entry(let entry): entry.dto
            case .mark(let mark): mark.dto
            }
        }
    }

    func page(before: UInt64?, limit: Int, parent: UUID?) -> ChatReply {
        guard let parent else { return .page(page(before: before, limit: limit, of: mainEntries)) }
        guard let child = conversation.subagentConversations.first(where: { $0.id == parent }) else { return .refused(.invalid) }
        return .page(page(before: before, limit: limit, of: child.entries.map(PageItem.entry)))
    }

    private func page(before: UInt64?, limit: Int, of entries: [PageItem]) -> ChatDTO.Page {
        let older = entries.prefix { before == nil || $0.sequence < before! }
        var first = older.endIndex, bytes = 0
        while first > older.startIndex, older.endIndex - first < limit {
            bytes += older[first - 1].textBytes
            if bytes > environment.timing.pageBytes, first < older.endIndex { break }
            first -= 1
        }
        let page = older[first...], turns = Set(page.compactMap(\.turnID))
        return ChatDTO.Page(
            entries: page.map(\.dto), turns: conversation.turns.filter { turns.contains($0.id) }.map(describe),
            hasMore: first > older.startIndex, revision: revision
        )
    }

    /// Never waits for a window. One that fell behind hears it once, and nothing more until it asks for the state again.
    private func tell(_ change: ChatDTO.Update.Change) {
        revision += 1
        tellGauge()
        windows.removeAll { !$0.isOpen }
        guard !windows.isEmpty else { return }
        func frame(_ change: ChatDTO.Update.Change) -> Frame? {
            let update = ChatDTO.Update(chat: key.id, epoch: environment.epoch, revision: revision, change: change)
            guard let frame = try? Message.encode(Event.chatUpdate(update)), frame.body.count <= environment.timing.updateBytes else { return nil }
            return frame
        }
        guard let resync = frame(.resync) else { return }
        // More than a window takes would end its connection, and the terminals in it. The state has pages.
        let update = frame(change)
        windows.removeAll { window in
            guard let update, window.queuedBytes() <= environment.timing.windowBacklog else {
                window.send(resync)
                return true
            }
            window.send(update)
            return false
        }
    }

    private func tellTurn(_ id: UUID) {
        if let turn = conversation.turns.last(where: { $0.id == id }) { tell(.turn(describe(turn))) }
    }

    private func tellSummary() { tell(.summary(conversation.record.summary(isActive: isWorking))) }
    private func tellConnection() { tell(.connection(state, continuity)) }
    private func tellContext() { tell(.context(contextState)) }

    private var state: ChatDTO.Connection {
        guard let connection else { return .closed }
        return connection.isReady ? .ready : .opening
    }

    private var continuity: ChatDTO.Continuity {
        if canResume { return .resumable }
        // A message that never left Nexo is nothing that the CLI should know of.
        let isNew = conversation.turns.allSatisfy { $0.turn.state == .failed && $0.entries.count == 1 || $0.turn.state == .submitted }
        return isNew && !conversation.mayLackTurns ? .new : .lost
    }

    /// The session is the one that the CLI said, in the account that is still chosen.
    private var canResume: Bool {
        guard conversation.record.nativeSessionID != nil, let binding = file.binding else { return false }
        return conversation.record.providerAccountId == Self.name(binding.accountID) && binding.provider == conversation.record.provider
    }

    private var capabilities: ChatDTO.Capabilities {
        connection?.adapter.capabilities.dto ?? knownCapabilities ?? ChatDTO.Capabilities()
    }

    /// Of a connection that is not open, by what was proven with what is installed.
    private func readCapabilities() async {
        knownCapabilities = nil
        guard let (installation, evidence, account) = await proof() else { return }
        knownCapabilities = adapter(for: installation, evidence, account).capabilities.dto
    }

    private func proof() async -> (ChatInstallation, ChatControlEvidence, account: UUID)? {
        guard let account = file.binding?.accountID, conversation.record.providerAccountId == Self.name(account),
              let installation = await environment.runtime.installation(of: conversation.record.provider),
              let evidence = environment.runtime.evidence(for: installation, account: account) else { return nil }
        return (installation, evidence, account)
    }

    private static func name(_ account: UUID) -> String { account.uuidString.lowercased() }

    /// Without `servers`, one that has none: also then the ones of the project stay out.
    private func adapter(
        for installation: ChatInstallation, _ evidence: ChatControlEvidence, _ account: UUID, servers: ChatSessionServers = .none
    ) -> ChatAdapter {
        ChatAdapter(
            chatID: key.id, provider: conversation.record.provider, version: installation.version, accountID: Self.name(account),
            evidence: evidence, servers: servers
        )
    }

    // MARK: Title, draft and attachments

    func rename(_ title: String) -> ChatReply {
        guard !isGone else { return .refused(.unknownChat) }
        let old = conversation
        var isValid = false
        conversation.update { isValid = $0.rename(title) }
        guard isValid else { return .refused(.invalid) }
        hasUnsavedConversation = true
        guard save() else {
            restore(old)
            return .refused(.storageFailed)
        }
        tellSummary()
        return .chat(summary)
    }

    func saveDraft(_ new: ChatDTO.Draft?, expecting: UUID) -> ChatReply {
        guard expecting == draftRevision else { return .refused(.outdated) }
        if let new {
            guard let new = ChatDraft(new, chat: key.id, at: environment.now()) else { return .refused(.invalid) }
            if let waiting = context.waiting {
                // With this id it would be taken for the message that waits, which may still come back and needs room for both.
                guard new.id != waiting.id else { return .refused(.alreadySent) }
                guard waiting.recovered(of: key.id).followed(by: new).isValid else { return .refused(.limitExceeded) }
            }
            do { try environment.store.save(new, of: conversation) } catch { return .refused(ChatDTO.Refusal(error)) }
            draft = new
        } else {
            guard environment.store.removeDraft(of: conversation) else { return .refused(.storageFailed) }
            draft = nil
        }
        hasUnsavedDraft = false
        draftRevision = UUID()
        tell(.draft(revision: draftRevision))
        return .draftSaved(revision: draftRevision)
    }

    func attachFile(at path: String, mediaType: String) -> ChatReply {
        do {
            return .attached(try environment.store.attach(path: path, mediaType: mediaType, to: conversation.record).dto)
        } catch {
            return .refused(ChatDTO.Refusal(error))
        }
    }

    // MARK: Choices

    func select(
        _ selected: ChatDTO.Selection, operation: UUID, expecting: UUID, isFullAccessConfirmed: Bool
    ) async -> ChatReply {
        guard !isOccupied, !isEnded else { return .refused(.busy) }
        // Also while the message is on its way to the CLI, and with a subagent: another choice would take the connection from it.
        guard !isWorking else { return .refused(.turnActive) }
        isOccupied = true
        defer { isOccupied = false }
        let wanted = ChatSelection(selected)
        guard wanted.modelID.map(ChatSettings.isSafeIdentifier) ?? true else { return .refused(.invalid) }
        guard case .ready(let profile) = await environment.profiles.profile(wanted.accountID),
              profile.binding.provider == conversation.record.provider else { return .refused(.accountUnavailable) }
        let isSame = file.binding == profile.binding
        // What was said to one account does not go to another by itself.
        if let old = file.binding, old.accountID != profile.binding.accountID, !conversation.turns.isEmpty {
            return .refused(.unsupported)
        }
        let before = await selection.snapshot(), staged: ChatSelectionResult
        do {
            staged = try await selection.stage(wanted, id: operation, expecting: expecting, fullAccessConfirmed: isFullAccessConfirmed)
        } catch {
            return .refused(ChatDTO.Refusal(error))
        }
        // A request that is repeated answers what is chosen by now, which may be something else. That is on the disk already.
        guard staged.revision != before.revision, let desired = staged.desired else { return .selection(staged.dto(model: confirmedModel)) }
        let oldConversation = conversation, oldFile = file
        file.desired = desired
        file.binding = profile.binding
        conversation.update { record in
            record.use(account: Self.name(desired.accountID))
            record.permissionMode = desired.permission
            record.modelId = desired.modelID
            record.reasoningEffort = desired.reasoning?.rawValue
            if !isSame { record.nativeSessionID = nil }
        }
        hasUnsavedFile = true
        hasUnsavedConversation = true
        guard save() else {
            file = oldFile
            restore(oldConversation)
            let now = await selection.undo(operation, to: before)
            // Something else may have shown it meanwhile.
            if now != choice {
                choice = now
                tell(.selection(now.dto(model: confirmedModel)))
            }
            return .refused(.storageFailed)
        }
        choice = staged
        // They were in the configuration of the other account.
        if !isSame { takenNames = [] }
        // Another model has another window.
        context.forgetUsage()
        // The next turn opens with what was chosen.
        if let connection { close(connection, .other) }
        await readCapabilities()
        let answer = choice.dto(model: confirmedModel)
        tell(.selection(answer))
        tell(.capabilities(capabilities))
        tellContext()
        tellConnection()
        return .selection(answer)
    }

    /// Everything that can be known before a process starts.
    private func makePlan() async -> Result<Plan, ChatDTO.Refusal> {
        let record = conversation.record
        choice = await selection.snapshot()
        guard let desired = choice.desired, let binding = file.binding, binding.accountID == desired.accountID,
              record.providerAccountId == Self.name(desired.accountID) else { return .failure(.accountRequired) }
        guard case .ready(let profile) = await environment.profiles.profile(desired.accountID, matching: binding),
              binding.provider == record.provider else { return .failure(.accountUnavailable) }
        let runtime = environment.runtime
        guard let installation = await runtime.installation(of: record.provider),
              let evidence = runtime.evidence(for: installation, account: desired.accountID),
              adapter(for: installation, evidence, desired.accountID).canOpenControlledSession else { return .failure(.providerUnavailable) }
        let catalog = await environment.profiles.models(
            accountID: desired.accountID, version: installation.version, from: runtime.catalog(for: evidence)
        )
        guard case .fresh(let offered) = catalog else { return .failure(.providerUnavailable) }
        guard offered.provenPermissionModes.contains(desired.permission),
              ChatSelectionController.resolve(desired, in: offered) != nil else { return .failure(.unsupported) }
        guard let folder = await folder() else { return .failure(.placeUnavailable) }
        guard let tools = chooseTools(evidence).tools else { return .failure(.serverUnavailable) }
        guard await environment.makeRoom(key) else { return .failure(.limitExceeded) }
        return .success(Plan(
            profile: profile, installation: installation, evidence: evidence, folder: folder, catalog: catalog, tools: tools
        ))
    }

    /// The one that the chat was made in, as the disk has it now.
    private func folder() async -> ChatFolder? {
        let record = conversation.record, places = environment.places
        if environment.gauge.isLeaving(worktree: file.worktree, folder: record.worktreePath) { return nil }
        let folder = key.workspace == ChatPlaces.noProject
            ? places.ownFolder(of: key.id) : await places.folder(of: key.workspace, worktree: file.worktree)
        guard let folder, folder.path.utf8.elementsEqual(record.worktreePath.utf8) else { return nil }
        return folder
    }

    // MARK: Options

    /// From what the disk and the environment have now.
    private func chooseTools(_ evidence: ChatControlEvidence?) -> ChatSessionTools.Choice {
        ChatSessionTools.choose(
            from: environment.profiles.servers.snapshot(), options, in: key.workspace, for: conversation.record.provider,
            proven: evidence?.serverTransports ?? [], variable: environment.runtime.variable
        )
    }

    func readServers() async -> ChatReply {
        guard !isGone else { return .refused(.unknownChat) }
        let evidence = await proof()?.1, list = environment.profiles.servers.snapshot()
        let taken = Set(list.servers.servers.filter { takenNames.contains($0.name) }.map(\.id))
        return .mcpSettings(list.dto(chat: ChatDTO.ChatServers(
            revision: options.revision, uses: chooseTools(evidence).uses.map { use in
                let problem = use.problem ?? (use.isOn && taken.contains(use.server) ? .nameTaken : nil)
                return .init(server: use.server, isOn: use.isOn, problem: problem?.dto)
            }
        )))
    }

    /// Also in the middle of a turn: what is running stays as it is, and the next session has it.
    func setServer(_ server: UUID, isOn: Bool, expecting: UUID) async -> ChatReply {
        guard !isGone else { return .refused(.unknownChat) }
        guard !isEnded else { return .refused(.busy) }
        guard expecting == options.revision else { return .refused(.outdated) }
        let list = environment.profiles.servers.snapshot().servers
        guard list.enabled(in: key.workspace, for: conversation.record.provider).contains(where: { $0.id == server }) else {
            return .refused(.invalid)
        }
        let oldOptions = options, oldFile = file.options
        options.set(server, isOn: isOn, known: Set(list.servers.map(\.id)))
        file.options = options
        hasUnsavedFile = true
        guard save() else {
            options = oldOptions
            file.options = oldFile
            return .refused(.storageFailed)
        }
        return await readServers()
    }

    func readSkills(refresh: Bool) async -> ChatReply {
        guard !isGone else { return .refused(.unknownChat) }
        guard let binding = file.binding, conversation.record.providerAccountId == Self.name(binding.accountID) else {
            return .refused(.accountRequired)
        }
        let profiles = environment.profiles, runtime = environment.runtime
        let profile: ChatLaunchProfile
        switch await profiles.profile(binding.accountID, matching: binding) {
        case .ready(let found): profile = found
        case .unavailable(let state): return .skills(.init(ChatProbeResult.unavailable(.account(state))))
        }
        guard let installation = await runtime.installation(of: binding.provider) else {
            return .skills(.init(.unavailable(.account(.notInstalled))))
        }
        guard let evidence = runtime.evidence(for: installation, account: binding.accountID) else {
            return .skills(.init(.unavailable(.account(.incompatibleVersion))))
        }
        guard evidence.skills else { return .skills(.init(.unavailable(.unsupported))) }
        guard let folder = await folder() else { return .refused(.placeUnavailable) }
        let gauge = environment.gauge, place = place
        return .skills(.init(await profiles.skills(of: profile, installation, in: folder, refresh: refresh, runtime) {
            gauge.mayAsk(in: place)
        }))
    }

    // MARK: Sending

    func send(_ message: ChatDTO.Draft) async -> ChatReply {
        guard let new = ChatDraft(message, chat: key.id, at: environment.now()) else { return .refused(.invalid) }
        if let answer = repeated(new) { return answer }
        if let waiting = context.waiting {
            guard waiting.id == new.id else { return .refused(.busy) }
            return new.isSame(as: waiting) ? .waiting(waiting.dto(of: key.id)) : .refused(.conflict)
        }
        guard !context.knows(new.id) else { return .refused(.conflict) }
        return context.running == nil ? await submit(new) : hold(new)
    }

    /// Why the message cannot be sent, whatever the CLI is doing.
    private func refusal(of new: ChatDraft) -> ChatDTO.Refusal? {
        guard new.text.contains(where: { !$0.isWhitespace }) || !new.attachments.isEmpty else { return .invalid }
        return new.text.utf8.count <= ChatLimits.messageBytes ? nil : .tooLarge
    }

    /// What the CLI gets of each one. Nexo sends its own copy, and never what is in the place of the file now.
    private func contents(of new: ChatDraft, for provider: ChatProvider) -> Result<[ChatAttachmentContent], ChatDTO.Refusal> {
        guard new.attachments.allSatisfy({ ChatAttachmentContent.imageTypes.contains($0.mediaType) }) else {
            return .failure(.attachmentUnsupported)
        }
        var contents: [ChatAttachmentContent] = [], room = ChatAttachmentContent.maximumBytes
        for attachment in new.attachments {
            guard attachment.sizeBytes <= UInt64(room) else { return .failure(.tooLarge) }
            room -= Int(attachment.sizeBytes)
            let store = environment.store, record = conversation.record
            guard let file = store.location(of: attachment, in: record),
                  let data = store.contents(of: attachment, in: record, limit: Int(attachment.sizeBytes)) else {
                return .failure(.fileUnavailable)
            }
            // Codex opens the file by itself.
            contents.append(ChatAttachmentContent(mediaType: attachment.mediaType, file: file, data: provider == .codex ? Data() : data))
        }
        return .success(contents)
    }

    /// `waiting` is the revision of the one that waited for a compaction. It leaves there in the same write as it gets here.
    private func submit(_ new: ChatDraft, waiting: UUID? = nil) async -> ChatReply {
        guard !isOccupied, !isEnded else { return .refused(.busy) }
        guard conversation.activeTurn == nil else { return .refused(.turnActive) }
        if let refusal = refusal(of: new) { return .refused(refusal) }
        guard !isStorageFailing || save() else { return .refused(.storageFailed) }
        isOccupied = true
        defer { isOccupied = false }
        if !new.attachments.isEmpty {
            await readCapabilities()
            guard capabilities.takesAttachments else { return .refused(.attachmentUnsupported) }
        }

        let plan: Plan
        switch await makePlan() {
        case .success(let made): plan = made
        case .failure(let refusal): return .refused(refusal)
        }
        guard !isEnded else { return .refused(.serviceUnavailable) }
        let attachments: [ChatAttachmentContent]
        switch contents(of: new, for: plan.installation.provider) {
        case .success(let found): attachments = found
        case .failure(let refusal): return .refused(refusal)
        }
        // The person may have taken it back meanwhile.
        guard context.waiting?.revision == waiting else { return .refused(.outdated) }

        let old = conversation, oldContext = context, store = environment.store, reader = ChatMentionReader(folder: plan.folder), turn: ChatTurn
        do {
            turn = try conversation.send(new, at: environment.now(), point: { mentioned in
                // From the disk: what is only in the memory may never get there.
                guard case .loaded(let other, _) = store.read(mentioned.targetChatID, in: mentioned.targetWorkspaceID) else { return nil }
                return other.point
            }, kind: reader.kind)
        } catch {
            return .refused(error == .invalidMention ? .mentionUnavailable : error == .limitExceeded ? .limitExceeded : .invalid)
        }
        guard case .message(let sent)? = conversation.turns.last?.entries.first?.item, let prompt = ChatPrompt.text(of: sent) else {
            conversation = old
            return .refused(.tooLarge)
        }
        conversation.update { record in
            record.providerVersion = plan.installation.version
            if old.turns.isEmpty, record.title.isEmpty { record.suggest(title: Self.title(from: new.text)) }
        }
        // Whoever ends the service, or takes the worktree away, either sees this turn or comes before it.
        if let working {
            switch environment.gauge.start(key, working) {
            case .started: break
            case .closed:
                conversation = old
                return .refused(.serviceUnavailable)
            case .placeLeaving:
                conversation = old
                return .refused(.placeUnavailable)
            }
        }
        hasUnsavedConversation = true
        context.takeWaiting()
        guard save() else {
            context = oldContext
            restore(old)
            return .refused(.storageFailed)
        }
        leaveDraft(new.id)
        if waiting != nil { tellContext() }
        tellEntry(sent.id, in: turn.id)
        tellTurn(turn.id)
        tellSummary()
        // From here on the answer is only that it is on the disk.
        Task { await deliver(turn, prompt, attachments, plan) }
        return .sent(ChatDTO.Receipt(messageID: sent.id, turnID: turn.id, isRepeated: false))
    }

    /// It is somewhere else by now.
    private func leaveDraft(_ id: UUID) {
        guard draft?.id == id else { return }
        environment.store.removeDraft(of: conversation)
        draft = nil
        hasUnsavedDraft = false
        draftRevision = UUID()
        tell(.draft(revision: draftRevision))
    }

    /// The answer of before to a message that is already in the chat.
    private func repeated(_ new: ChatDraft) -> ChatReply? {
        for entry in conversation.turns.lazy.flatMap(\.entries) where entry.itemID == new.id {
            guard case .message(let message) = entry.item, message.isSame(as: new) else { return .refused(.conflict) }
            return .sent(ChatDTO.Receipt(messageID: message.id, turnID: message.turnID, isRepeated: true))
        }
        return nil
    }

    /// The first line with something in it.
    static func title(from text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first { $0.contains { !$0.isWhitespace } } ?? ""
        let words = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.count > 60 ? words.prefix(59).trimmingCharacters(in: .whitespaces) + "…" : words
    }

    private func deliver(_ turn: ChatTurn, _ prompt: String, _ attachments: [ChatAttachmentContent], _ plan: Plan) async {
        guard let connection = await connect(plan), isWaiting(turn), await environment.profiles.isCurrent(plan.profile),
              connection.isOpen, isWaiting(turn), await selection.beginTurn(turn.id, on: connection.id) != nil else {
            return giveUp(turn)
        }
        turnOfSelection = turn.id
        guard connection.isOpen, isWaiting(turn) else { return giveUp(turn) }
        // After the last wait, and before the first byte.
        file.attempt = .init(turnID: turn.id, messageID: turn.userMessageID, connectionID: connection.id)
        hasUnsavedFile = true
        guard save(), let exchange = try? connection.adapter.apply(.send(turn: turn, text: prompt, attachments: attachments)) else {
            return giveUp(turn)
        }
        connection.timer?.cancel()
        connection.turns += 1
        connection.turn = turn.id
        connection.hasEndedTurn = false
        connection.delivery = .waiting(write: connection.lastWrite + 1)
        take(exchange, from: connection)
    }

    /// It is on its way out, and the person did not ask to stop it.
    private func isWaiting(_ turn: ChatTurn) -> Bool {
        conversation.activeTurn?.id == turn.id && stopping != turn.id && !isEnded
    }

    /// Nothing of it went out, and that is known.
    private func giveUp(_ turn: ChatTurn) {
        guard conversation.activeTurn?.id == turn.id else { return }
        endTurn(turn.id, .failed, .other)
        if let connection, connection.turns == 0 { close(connection, .other) }
    }

    private func endTurn(_ id: UUID, _ state: ChatTurn.State, _ reason: ChatTurn.FailureReason?) {
        guard var turn = conversation.turns.last(where: { $0.id == id })?.turn, (try? turn.transition(to: state, reason: reason)) != nil
        else { return }
        keep(.turnChanged(turn))
        finish(id)
    }

    // MARK: Context

    private var contextState: ChatDTO.Context {
        context.dto(
            session: conversation.record.nativeSessionID, choosesAutoCompact: capabilities.choosesAutoCompact, chat: key.id
        )
    }

    func readContext() async -> ChatReply {
        guard !isGone else { return .refused(.unknownChat) }
        await readCapabilities()
        return .context(contextState)
    }

    /// Only in what the service opens from here on. The configuration of the CLI is not touched.
    func setAutoCompact(_ isOn: Bool) async -> ChatReply {
        guard !isGone else { return .refused(.unknownChat) }
        guard !isOccupied, !isEnded else { return .refused(.busy) }
        guard !isWorking else { return .refused(.turnActive) }
        isOccupied = true
        defer { isOccupied = false }
        await readCapabilities()
        guard capabilities.choosesAutoCompact else { return .refused(.unsupported) }
        guard context.autoCompact != isOn else { return .context(contextState) }
        let old = context
        context.choose(autoCompact: isOn)
        guard save() else {
            restore(old)
            return .refused(.storageFailed)
        }
        if let connection { close(connection, .other) }
        tellContext()
        return .context(contextState)
    }

    /// Between turns, and only when the person asks. The answer is only that it is on the disk.
    func compact(_ operation: UUID) async -> ChatReply {
        guard !isGone else { return .refused(.unknownChat) }
        if context.knows(operation) || conversation.compactions.contains(where: { $0.id == operation }) { return .context(contextState) }
        guard !conversation.hasMessage(operation), context.waiting?.id != operation else { return .refused(.conflict) }
        guard !isOccupied, !isEnded, context.waiting == nil else { return .refused(.busy) }
        guard !isWorking else { return .refused(context.isActive ? .busy : .turnActive) }
        guard canResume, !conversation.turns.isEmpty else { return .refused(.nothingToResume) }
        guard !isStorageFailing || save() else { return .refused(.storageFailed) }
        isOccupied = true
        defer { isOccupied = false }
        await readCapabilities()
        let plan: Plan
        switch await makePlan() {
        case .success(let made): plan = made
        case .failure(let refusal): return .refused(refusal)
        }
        guard plan.evidence.compaction else { return .refused(.unsupported) }
        guard !isEnded else { return .refused(.serviceUnavailable) }
        let old = context
        var next = context
        next.start(operation, at: environment.now())
        // What is refused here never was: nothing of the chat changed yet.
        switch environment.gauge.start(key, live(with: next)) {
        case .started: break
        case .closed: return .refused(.serviceUnavailable)
        case .placeLeaving: return .refused(.placeUnavailable)
        }
        context = next
        guard save() else {
            environment.gauge.takeBack(key)
            restore(old)
            return .refused(.storageFailed)
        }
        tellContext()
        tellSummary()
        Task { await deliverCompaction(operation, plan) }
        return .context(contextState)
    }

    private func deliverCompaction(_ id: UUID, _ plan: Plan) async {
        compactionOpening = id
        let connection = await connect(plan)
        compactionOpening = nil
        guard let connection, isCompacting(id), await environment.profiles.isCurrent(plan.profile), connection.isOpen, isCompacting(id),
              await selection.beginTurn(id, on: connection.id) != nil else { return giveUpCompaction(id) }
        turnOfSelection = id
        guard connection.isOpen, isCompacting(id) else { return giveUpCompaction(id) }
        // After the last wait, and before the first byte. Tried on a copy: what the CLI cannot do was never an attempt.
        var adapter = connection.adapter
        guard let exchange = try? adapter.apply(.compact(id: id)) else { return giveUpCompaction(id) }
        context.attempt()
        guard save() else { return giveUpCompaction(id) }
        connection.adapter = adapter
        connection.timer?.cancel()
        connection.turns += 1
        connection.turn = nil
        connection.compaction = id
        connection.hasEndedTurn = false
        connection.delivery = .waiting(write: connection.lastWrite + 1)
        take(exchange, from: connection)
        guard connection.isOpen, isCompacting(id) else { return }
        expire(connection, after: environment.timing.compaction) { $0.isCompacting(id) }
    }

    private func isCompacting(_ id: UUID) -> Bool { context.running == id && !isEnded }

    /// Nothing of it went out, and that is known.
    private func giveUpCompaction(_ id: UUID) {
        guard context.running == id else { return }
        settle(ChatCompaction(id: id, origin: .manual, state: .failed, failureReason: .other))
        if let connection, connection.turns == 0 { close(connection, .other) }
    }

    private func observe(_ said: ChatCompaction, _ connection: Connection) {
        let isRequested = context.running == said.id
        var compaction = said
        if isRequested, said.state == .unknown, case .waiting(let write) = connection.delivery, connection.inFlight != write {
            // The bytes are still here. This one is not a doubt.
            compaction.state = .failed
            compaction.failureReason = .processExited
        }
        if compaction.state == .completed {
            // What the conversation does not take is not true for anybody.
            guard keep(.compactionUpdated(compaction), connection) else { return }
            if let mark = conversation.compactions.last { tell(.entry(mark.dto, replacing: nil)) }
        }
        guard isRequested, compaction.state != .running else {
            context.update(compaction, at: environment.now())
            saveSoon()
            return tellContext()
        }
        connection.hasEndedTurn = true
        settle(compaction)
    }

    /// The one that the person asked for is over. What waits for it goes to the CLI only when it was done.
    private func settle(_ compaction: ChatCompaction) {
        context.update(compaction, at: environment.now())
        if compaction.state == .completed, context.waiting != nil, !isEnded, !isOccupied {
            Task { await sendWaiting() }
        } else {
            giveBack()
        }
        save()
        tellContext()
        tellSummary()
    }

    // MARK: The message that waits

    private func hold(_ new: ChatDraft) -> ChatReply {
        guard !isOccupied, !isEnded else { return .refused(.busy) }
        // What waits is only text.
        guard new.attachments.isEmpty else { return .refused(.attachmentUnsupported) }
        if let refusal = refusal(of: new) { return .refused(refusal) }
        // It may have to come back to where something else is by then.
        guard draft?.id == new.id || new.followed(by: draft).isValid else { return .refused(.limitExceeded) }
        guard !isStorageFailing || save() else { return .refused(.storageFailed) }
        let old = context
        guard context.hold(new), let waiting = context.waiting else { return .refused(.busy) }
        guard save() else {
            restore(old)
            return .refused(.storageFailed)
        }
        leaveDraft(new.id)
        tellContext()
        return .waiting(waiting.dto(of: key.id))
    }

    private func sendWaiting() async {
        guard let waiting = context.waiting, context.running == nil else { return }
        if case .sent = await submit(waiting.draft(of: key.id), waiting: waiting.revision) { return }
        guard context.waiting?.revision == waiting.revision else { return }
        giveBack()
        tellContext()
        tellSummary()
    }

    func cancelWaiting(_ message: UUID, expecting: UUID) -> ChatReply {
        guard !isGone else { return .refused(.unknownChat) }
        guard let waiting = context.waiting, waiting.id == message else {
            // The answer of before may have been lost.
            if conversation.hasMessage(message) { return .refused(.alreadySent) }
            return draft?.id == message ? .draftSaved(revision: draftRevision) : .refused(.outdated)
        }
        guard waiting.revision == expecting else { return .refused(.outdated) }
        guard giveBack() else { return .refused(.limitExceeded) }
        tellContext()
        tellSummary()
        return .draftSaved(revision: draftRevision)
    }

    /// What waited is in the field again. It never went to the CLI. False when the field has no room for it.
    @discardableResult
    private func giveBack() -> Bool {
        guard let waiting = context.waiting else { return true }
        guard putInDraft(waiting.recovered(of: key.id)) else {
            context.stopSending()
            return false
        }
        context.takeWaiting()
        save()
        return true
    }

    /// Before what the person wrote there meanwhile. False when both do not fit, and then nothing changes.
    private func putInDraft(_ message: ChatDraft) -> Bool {
        let joined = draft?.id == message.id ? message : message.followed(by: draft)
        guard joined.isValid else { return false }
        draft = joined
        hasUnsavedDraft = true
        draftRevision = UUID()
        tell(.draft(revision: draftRevision))
        return true
    }

    // MARK: Stopping and resuming

    func interrupt(_ id: UUID) -> ChatReply {
        guard conversation.turns.contains(where: { $0.id == id }) else { return .refused(.unknownTurn) }
        guard conversation.activeTurn?.id == id, stopping != id else { return .done }
        stopping = id
        tellTurn(id)
        // `deliver` sees it, and nothing goes out.
        guard let connection else { return .done }
        guard connection.turn == id else {
            close(connection, .other)
            return .done
        }
        guard connection.adapter.capabilities.interrupt, let exchange = try? connection.adapter.apply(.interrupt(turnID: id)) else {
            close(connection, .other)
            return .done
        }
        take(exchange, from: connection)
        expire(connection, after: environment.timing.interruption) { $0.stopping == id }
        return .done
    }

    func resume() async -> ChatReply {
        guard !isOccupied, !isEnded else { return .refused(.busy) }
        guard conversation.activeTurn == nil, !context.isActive else { return .refused(.turnActive) }
        guard canResume, !conversation.turns.isEmpty else { return .refused(.nothingToResume) }
        guard !isStorageFailing || save() else { return .refused(.storageFailed) }
        isOccupied = true
        switch await makePlan() {
        case .failure(let refusal):
            isOccupied = false
            return .refused(refusal)
        case .success(let plan):
            Task {
                defer { isOccupied = false }
                guard let connection = await connect(plan), connection.turns == 0 else { return }
                await look(into: connection)
                if connection.isOpen { rest(connection) }
            }
            return .done
        }
    }

    /// Asks the CLI how the last turn ended, when nobody knows. Nothing is sent again, whatever it says.
    private func look(into connection: Connection) async {
        guard let last = conversation.turns.last?.turn, last.state == .unknown, connection.adapter.capabilities.reconcile,
              let exchange = try? connection.adapter.apply(.probeTurn(userMessageID: last.userMessageID)) else { return }
        expire(connection, after: environment.timing.probe) { $0.connection?.probing != nil }
        await withCheckedContinuation { waiter in
            connection.probing = waiter
            take(exchange, from: connection)
        }
    }

    // MARK: Questions

    func reply(to id: UUID, of turn: UUID, with option: String) -> ChatReply {
        if let old = settled.last(where: { $0.id == id }) {
            return old.option == option ? .answered(old.outcome.dto) : .refused(.conflict)
        }
        guard let place = questions.firstIndex(where: { $0.request.id == id && $0.request.turnID == turn }) else {
            return .refused(.unknownQuestion)
        }
        if let answer = questions[place].answer { return answer == option ? .answered(nil) : .refused(.conflict) }
        guard questions[place].request.details.options.contains(where: { $0.id == option }) else { return .refused(.invalid) }
        guard let connection, connection.isOpen else { return .refused(.unknownQuestion) }
        // Tried on a copy: what cannot be answered leaves no mark, and what can goes to the disk before it goes out.
        var adapter = connection.adapter
        guard let exchange = try? adapter.apply(.replyToPermission(turnID: turn, id: id, optionID: option)) else {
            return .refused(.unsupported)
        }
        let old = file.reply
        file.reply = .init(turnID: turn, questionID: id, optionID: option)
        hasUnsavedFile = true
        guard save() else {
            file.reply = old
            return .refused(.storageFailed)
        }
        connection.adapter = adapter
        questions[place].answer = option
        tell(.question(questions[place].request.dto(answer: option)))
        take(exchange, from: connection)
        return .answered(nil)
    }

    private func settle(_ id: UUID, _ outcome: ChatPermissionRequest.Resolution) {
        guard let place = questions.firstIndex(where: { $0.request.id == id }) else { return }
        settled.append((id, questions[place].answer, outcome))
        if settled.count > 128 { settled.removeFirst() }
        questions.remove(at: place)
        tell(.questionSettled(id, outcome.dto))
    }

    // MARK: Connection

    /// Waits until the CLI confirmed what the person chose. `nil` when it did not, and then nothing is open.
    private func connect(_ plan: Plan) async -> Connection? {
        if let turnOfSelection { await selection.endTurn(turnOfSelection) }
        turnOfSelection = nil
        if let connection, connection.isReady, connection.isOpen, connection.choice == choice.revision,
           connection.plan.profile == plan.profile, connection.plan.installation == plan.installation,
           connection.plan.folder == plan.folder, connection.plan.tools == plan.tools,
           connection.turns == 0 || connection.adapter.capabilities.multipleTurnsPerConnection {
            return connection
        }
        if let connection { close(connection, .other) }
        guard await departure(within: environment.timing.ending), !isEnded else { return nil }
        let id = UUID()
        do {
            try await selection.bind(ChatSelectionSession(id: id, profile: plan.profile, version: plan.installation.version))
        } catch {
            return nil
        }
        choice = await selection.confirm(using: plan.catalog, from: Opening(session: self, plan: plan))
        tell(.selection(choice.dto(model: confirmedModel)))
        guard let connection, connection.id == id, connection.isOpen else { return nil }
        guard choice.state == .confirmed else {
            close(connection, .other)
            return nil
        }
        connection.isReady = true
        tellConnection()
        tell(.capabilities(capabilities))
        return connection
    }

    /// Opening and choosing are one thing for these CLIs: what is chosen goes in the command line, or in the first lines.
    private struct Opening: ChatSelectionSource {
        let session: ChatSession
        let plan: Plan

        func applySelection(
            _ selection: ChatCLISelection, in session: ChatSelectionSession, deadline: ContinuousClock.Instant
        ) async -> ChatCLISelectionReply {
            await self.session.open(selection, as: session.id, plan)
        }

        /// A connection with a doubt is closed, and never asked again.
        func readSelection(in session: ChatSelectionSession, deadline: ContinuousClock.Instant) async -> ChatCLISelectionReply { .unknown }
    }

    private static func native(_ selection: ChatCLISelection) -> NexoChat.ChatSelection {
        let effort: String? = if case .level(let id) = selection.reasoning { id } else { nil }
        return NexoChat.ChatSelection(
            modelID: selection.modelID == ChatProvenCatalog.defaultModel ? nil : selection.modelID, effort: effort,
            permissionMode: selection.permission
        )
    }

    private func open(_ selected: ChatCLISelection, as id: UUID, _ plan: Plan) async -> ChatCLISelectionReply {
        guard connection == nil, leaving == nil, !isEnded, stopping == nil || stopping != conversation.activeTurn?.id,
              compactionOpening == nil || compactionOpening == context.running else {
            return .refused(.sessionUnavailable)
        }
        // What the person took away meanwhile does not start.
        guard chooseTools(plan.evidence).tools == plan.tools else { return .refused(.sessionUnavailable) }
        let provider = conversation.record.provider, resumes = canResume, known = resumes ? conversation.record.nativeSessionID : nil
        // Claude Code takes the name of a new session from here, and says it back once it has the first message.
        let session = known ?? (provider == .claudeCode ? UUID().uuidString.lowercased() : nil)
        var adapter = adapter(for: plan.installation, plan.evidence, plan.profile.binding.accountID, servers: plan.tools.servers)
        let wanted = Self.native(selected)
        let exchange: ChatExchange, transport: any ChatTransport, inbox = ChatInbox(limit: environment.timing.processBacklog)
        do {
            // The person confirmed full access when choosing it, which the selection requires.
            if provider != .antigravity {
                _ = try adapter.apply(.applySelection(wanted, fullAccessConfirmed: wanted.permissionMode == .fullAccess))
            }
            guard let arguments = ChatCommandLine.arguments(
                for: provider, selection: adapter.claudeSelectionArguments, sessionID: session, resumes: resumes, servers: plan.tools.servers
            ) else { return .refused(.unsupported) }
            exchange = try adapter.apply(.open(cwd: plan.folder.path, sessionID: session, resume: resumes))
            let starting = Mutex<(any ChatTransport)?>(nil)
            transport = try environment.runtime.start(ChatLaunch(
                executable: plan.installation.executable, arguments: arguments,
                environment: plan.tools.environment(
                    over: plan.profile.environment.merging(adapter.contextEnvironment(autoCompact: context.autoCompact)) { $1 }
                ),
                directory: plan.folder.path, directoryIdentity: plan.folder.identity
            )) { event in
                if !inbox.take(event) { starting.withLock { $0 }?.stop() }
            }
            starting.withLock { $0 = transport }
            // It may have said too much before there was anything to stop.
            if inbox.overflowed { transport.stop() }
        } catch {
            return .refused(.failed)
        }
        let connection = Connection(
            id: id, plan: plan, choice: choice.revision, transport: transport, adapter: adapter, expected: selected
        )
        self.connection = connection
        tellConnection()
        Task {
            for await event in inbox.events {
                received(event, from: connection)
                inbox.handled(event)
            }
            // A process that says nothing more is over, whatever it did not say.
            received(.finished(observedProcessesGone: false), from: connection)
        }
        return await withCheckedContinuation { waiter in
            connection.opening = waiter
            take(exchange, from: connection)
        }
    }

    private func opened(_ effective: NexoChat.ChatSelection?, _ connection: Connection) {
        guard let waiter = connection.opening else { return }
        connection.opening = nil
        guard let effective else { return waiter.resume(returning: .refused(.mismatch)) }
        let wanted = Self.native(connection.expected)
        confirmedModel = effective.modelID
        // What was left for the CLI to choose is right whatever it is. All the rest has to be the same.
        waiter.resume(returning: .confirmed(connectionID: connection.id, effective: ChatCLISelection(
            modelID: wanted.modelID == nil ? connection.expected.modelID : effective.modelID ?? "",
            reasoning: wanted.effort == nil ? .modelDefault : .level(effective.effort ?? ""), permission: effective.permissionMode
        )))
    }

    private func received(_ event: ChatProcessEvent, from connection: Connection) {
        switch event {
        case .line(let line):
            guard connection.isOpen else { return }
            guard let exchange = try? connection.adapter.receive(line) else { return close(connection, .protocolViolation) }
            take(exchange, from: connection)
        case .oversizedLine:
            if connection.isOpen { take(connection.adapter.discardOversizedLine(), from: connection) }
        case .unterminatedLine: break
        case .inputWritten(let id):
            if case .waiting(let write) = connection.delivery, write == id { connection.delivery = .sent }
            connection.inFlight = nil
            pump(connection)
        case .inputFailed(let id, let acceptedBytes, _):
            if case .waiting(let write) = connection.delivery, write == id, acceptedBytes > 0 { connection.delivery = .sent }
            connection.inFlight = nil
            // What it said before is still on the way. It may also never end by itself.
            expire(connection, after: environment.timing.ending) { _ in true }
        // The last lines come before the end of the output.
        case .exited: break
        case .launchFailed, .outputClosed, .outputFailed: close(connection, .processExited)
        case .finished(let observedProcessesGone):
            close(connection, .processExited)
            guard leaving === connection else { return }
            leaving = nil
            didAllLeave = observedProcessesGone
            departures.forEach { $0.resume() }
            departures = []
            tellGauge()
        }
    }

    private func take(_ exchange: ChatExchange, from connection: Connection) {
        for event in exchange.events { handle(event, connection) }
        guard connection.isOpen else { return }
        for write in exchange.writes {
            connection.lastWrite += 1
            connection.outgoing.append((connection.lastWrite, write.last == 10 ? Data(write.dropLast()) : write))
        }
        // A CLI that asks for more than it reads is not one of the versions that were proven.
        guard !connection.isBroken, connection.outgoing.count <= 256 else { return close(connection, .protocolViolation) }
        pump(connection)
        guard connection.hasEndedTurn, connection.isOpen else { return }
        if connection.adapter.capabilities.multipleTurnsPerConnection { return rest(connection) }
        guard connection.adapter.isReadingContext else { return close(connection, .other) }
        guard !connection.isMeasuring else { return }
        connection.isMeasuring = true
        expire(connection, after: environment.timing.contextReading) { _ in true }
    }

    private func pump(_ connection: Connection) {
        guard connection.isOpen, connection.inFlight == nil, let next = connection.outgoing.first else { return }
        switch connection.transport.send(next.json, id: next.id) {
        case .queued:
            connection.inFlight = next.id
            connection.outgoing.removeFirst()
        // The end of the process is on its way.
        case .busy, .closed: break
        case .invalidLine: close(connection, .protocolViolation)
        }
    }

    private func handle(_ event: ChatEvent, _ connection: Connection) {
        switch event {
        case .sessionOpened:
            takenNames = []
            keep(event, connection)
            save()
            tellConnection()
            if conversation.record.provider == .antigravity, connection.opening != nil {
                let wanted = Self.native(connection.expected)
                guard let exchange = try? connection.adapter.apply(
                    .applySelection(wanted, fullAccessConfirmed: wanted.permissionMode == .fullAccess)
                ) else { return opened(nil, connection) }
                take(exchange, from: connection)
            }
        case .sessionRejected, .selectionRejected:
            // Once open, the CLI is not in what the person chose anymore, and takes nothing else.
            if connection.opening == nil { close(connection, .other) } else { opened(nil, connection) }
        case .selectionConfirmed(let effective): opened(effective, connection)
        case .capabilitiesChanged: tell(.capabilities(capabilities))
        case .turnChanged(let turn):
            if turn.state == .unknown, case .waiting(let write) = connection.delivery, connection.inFlight != write {
                // The bytes are still here. This one is not a doubt.
                return endTurn(turn.id, .failed, .processExited)
            }
            guard keep(event, connection) else { return }
            if turn.state.isActive {
                saveSoon()
                tellTurn(turn.id)
            } else {
                connection.hasEndedTurn = true
                finish(turn.id)
            }
        case .messageDelta(let turnID, let messageID, let parent, let text):
            keep(event, connection)
            stream(ChatDTO.LiveText(messageID: messageID, turnID: turnID, parentID: parent, text: text))
        case .messageCompleted(let message):
            live.removeAll { $0.messageID == message.id }
            keepEntry(event, message.id, in: message.turnID, connection)
        case .subagentTail(let message, let replaced):
            keepEntry(event, message.id, in: message.turnID, replacing: replaced, connection)
        case .activityUpdated(let activity): keepEntry(event, activity.id, in: activity.turnID, connection)
        case .subagentUpdated(let child):
            // What the conversation does not take says nothing of what is going on.
            guard keep(event, connection) else { return }
            follow(child, connection)
            saveSoon()
            tellEntry(child.id, in: child.turnID)
        case .contextUsageUpdated(let usage):
            context.read(usage, at: environment.now())
            tellContext()
        case .compactionUpdated(let compaction): observe(compaction, connection)
        case .usageObserved(let window):
            let plan = connection.plan, date = environment.now(), profiles = environment.profiles
            Task { await profiles.observe(window, of: plan.profile, version: plan.installation.version, at: date) }
        case .skillsAnnounced(let list):
            let plan = connection.plan, date = environment.now(), profiles = environment.profiles
            Task { await profiles.observe(list, of: plan.profile, version: plan.installation.version, in: plan.folder, at: date) }
        case .permissionRequested(let request):
            questions.append((request, nil))
            tell(.question(request.dto(answer: nil)))
        case .permissionResolved(let id, let outcome): settle(id, outcome)
        case .interruptionRejected(let id):
            guard stopping == id else { return }
            stopping = nil
            connection.timer?.cancel()
            wakeEndings()
            tellTurn(id)
        case .historyMatch(let messageID, let state):
            if let state, !state.isActive, let turn = conversation.turns.last?.turn, turn.userMessageID == messageID,
               turn.state == .unknown, state != .unknown {
                endTurn(turn.id, state, nil)
            }
            connection.timer?.cancel()
            connection.probing?.resume()
            connection.probing = nil
        case .permissionResponseSent, .oversizedLineDiscarded, .unattributedSubagentActivity: break
        }
    }

    /// After the turn, a subagent that the CLI says is working holds the connection as the turn did.
    private func follow(_ child: ChatSubagent, _ connection: Connection) {
        let wasWorking = !workingChildren.isEmpty
        if child.state.isActive { workingChildren.insert(child.id) } else { workingChildren.remove(child.id) }
        guard conversation.activeTurn == nil, wasWorking == workingChildren.isEmpty else { return }
        tellGauge()
        tellSummary()
        guard connection.isOpen else { return }
        if workingChildren.isEmpty { rest(connection) } else { connection.timer?.cancel() }
    }

    /// Only the end of a text that is too long stays here. The whole of it comes with the message.
    private func stream(_ piece: ChatDTO.LiveText) {
        if let place = live.firstIndex(where: { $0.messageID == piece.messageID }) {
            live[place].text += piece.text
            if live[place].text.utf8.count > ChatLimits.messageBytes * 2 {
                live[place].text = String(live[place].text.suffix(ChatLimits.messageBytes / 4))
                live[place].isCut = true
            }
        } else {
            // As many as there may be agents at once. A window without one sees it when it is complete.
            guard live.count < 16 else { return }
            live.append(piece)
        }
        tell(.text(piece))
    }

    private func keepEntry(_ event: ChatEvent, _ id: UUID, in turn: UUID, replacing: UUID? = nil, _ connection: Connection) {
        guard keep(event, connection) else { return }
        saveSoon()
        tellEntry(id, in: turn, replacing: replacing)
    }

    private func tellEntry(_ id: UUID, in turn: UUID, replacing: UUID? = nil) {
        guard let entry = conversation.turns.last(where: { $0.id == turn })?.entries.last(where: { $0.itemID == id }) else { return }
        tell(.entry(entry.dto, replacing: replacing))
    }

    /// False when there is nothing new in it. What the conversation cannot take ends the connection that said it.
    @discardableResult
    private func keep(_ event: ChatEvent, _ connection: Connection? = nil) -> Bool {
        do {
            guard try conversation.apply(event, at: environment.now()) else { return false }
            // With the turn over, nobody knows of its subagents until the CLI says again that one works.
            if case .turnChanged(let turn) = event, !turn.state.isActive { workingChildren = [] }
            hasUnsavedConversation = true
            return true
        } catch {
            connection?.isBroken = true
            return false
        }
    }

    /// The turn has its last state.
    private func finish(_ id: UUID) {
        live = []
        // An answer that nobody confirmed may have been taken. Without one, nothing was allowed.
        for question in questions { settle(question.request.id, question.answer == nil ? .expired : .unconfirmed) }
        if stopping == id { stopping = nil }
        wakeEndings()
        keepWhatDidNotFit(id)
        save()
        tellTurn(id)
        tellSummary()
    }

    /// With the window full, what the person wrote did nothing. It is also in the field, for after a compaction or for another chat.
    private func keepWhatDidNotFit(_ id: UUID) {
        guard let last = conversation.turns.last(where: { $0.id == id }), last.turn.state == .failed,
              last.turn.failureReason == .contextFull,
              case .message(let message)? = last.entries.first?.item else { return }
        _ = putInDraft(ChatDraft(again: message, chat: key.id, at: environment.now()))
    }

    private func close(_ connection: Connection, _ reason: ChatTurn.FailureReason) {
        guard connection.isOpen else { return }
        connection.isOpen = false
        connection.isReady = false
        connection.timer?.cancel()
        if !connection.adapter.serverNamesTaken.isEmpty { takenNames = connection.adapter.serverNamesTaken }
        if let exchange = try? connection.adapter.disconnect(reason: reason) {
            for event in exchange.events { handle(event, connection) }
        }
        if let turn = conversation.activeTurn, connection.turn == turn.id { endTurn(turn.id, .unknown, reason) }
        if let id = connection.compaction, context.running == id { settle(ChatCompaction(id: id, origin: .manual, state: .unknown)) }
        opened(nil, connection)
        connection.probing?.resume()
        connection.probing = nil
        let hadChildren = !workingChildren.isEmpty
        workingChildren = []
        connection.outgoing = []
        connection.transport.stop()
        if self.connection === connection {
            self.connection = nil
            leaving = connection
        }
        confirmedModel = nil
        if hadChildren {
            tellGauge()
            tellSummary()
        }
        tellConnection()
        tell(.capabilities(capabilities))
        Task { await lost(connection.id) }
    }

    private func lost(_ connection: UUID) async {
        await selection.connectionLost(connection)
        let now = await selection.snapshot()
        guard now != choice else { return }
        choice = now
        tell(.selection(now.dto(model: confirmedModel)))
    }

    /// Ends the connection if it is still in the same place by then. One clock for each: what comes later takes its place.
    private func expire(_ connection: Connection, after time: Duration, if isStillThere: @escaping @Sendable (isolated ChatSession) -> Bool) {
        connection.timer?.cancel()
        connection.timer = Task {
            guard (try? await Task.sleep(for: time, clock: .suspending)) != nil, connection.isOpen, isStillThere(self) else { return }
            close(connection, .other)
        }
    }

    private func rest(_ connection: Connection) {
        guard workingChildren.isEmpty else {
            connection.timer?.cancel()
            return
        }
        expire(connection, after: environment.timing.idle) { !$0.isWorking }
    }

    /// False when the process of before is still there.
    private func departure(within time: Duration) async -> Bool {
        guard leaving != nil else { return true }
        let limit = Task {
            guard (try? await Task.sleep(for: time, clock: .suspending)) != nil else { return }
            departures.forEach { $0.resume() }
            departures = []
        }
        await withCheckedContinuation { departures.append($0) }
        limit.cancel()
        return leaving == nil
    }

    var place: (worktree: String?, folder: String) { (file.worktree, conversation.record.worktreePath) }

    /// Another chat needs the place, or its worktree is leaving. False when this one is using it.
    func giveRoom() async -> Bool {
        guard !isOccupied, !isWorking else { return false }
        if let connection { close(connection, .other) }
        return await departure(within: environment.timing.ending)
    }

    /// The service is leaving. What the CLI does not say that it stopped stays unknown, unless it never got it.
    func end(saving: Bool) async {
        isEnded = true
        leavesDisk = !saving
        // There may be no time for what comes next.
        giveBack()
        save()
        if let turn = conversation.activeTurn?.id, connection?.turn == turn {
            _ = interrupt(turn)
            let limit = Task {
                guard (try? await Task.sleep(for: environment.timing.lastInterruption, clock: .suspending)) != nil else { return }
                wakeEndings()
            }
            if conversation.activeTurn?.id == turn, stopping == turn { await withCheckedContinuation { endings.append($0) } }
            limit.cancel()
        }
        if let connection { close(connection, .processExited) }
        if let turn = conversation.activeTurn { endTurn(turn.id, .failed, .processExited) }
        if let compaction = context.running { giveUpCompaction(compaction) }
        save()
        _ = await departure(within: environment.timing.lastEnding)
    }

    // MARK: Putting away and deleting

    func archive(_ isArchived: Bool, isConfirmed: Bool) async -> ChatReply {
        guard !isGone else { return .refused(.unknownChat) }
        guard conversation.record.isArchived != isArchived else { return .chat(summary) }
        if isArchived, let refusal = await halt(isConfirmed: isConfirmed) { return .refused(refusal) }
        let old = conversation
        conversation.update { $0.isArchived = isArchived }
        hasUnsavedConversation = true
        guard save() else {
            restore(old)
            return .refused(.storageFailed)
        }
        tellSummary()
        return .chat(summary)
    }

    /// Nothing of it goes to the disk from here on, unless the chat stays. `nil` when it is over and may be deleted.
    func retire(isConfirmed: Bool) async -> ChatDTO.Refusal? {
        guard !isGone else { return nil }
        if let refusal = await halt(isConfirmed: isConfirmed) { return refusal }
        isEnded = true
        saving?.cancel()
        saving = nil
        return nil
    }

    /// The disk kept it whole.
    func stay() {
        isEnded = false
        if hasUnsaved { saveLater(environment.timing.retry) }
    }

    /// Who is looking at it asks again, and hears that it is not here.
    func leave() {
        isGone = true
        tell(.resync)
        windows = []
        tellGauge()
    }

    /// The conversation in the CLI itself.
    var native: (provider: ChatProvider, id: String)? {
        conversation.record.nativeSessionID.map { (conversation.record.provider, $0) }
    }

    /// Ends the turn, the subagents and the process. `nil` only when the CLI said how the turn ended and the system saw everything
    /// that it had started go away: any doubt is a refusal.
    private func halt(isConfirmed: Bool) async -> ChatDTO.Refusal? {
        guard !isOccupied, !isEnded else { return .busy }
        let wasWorking = isWorking
        guard !wasWorking || isConfirmed else { return .confirmationRequired }
        isOccupied = true
        defer { isOccupied = false }
        // What an earlier process left in doubt is not of this turn.
        if leaving == nil { didAllLeave = true }
        if let turn = conversation.activeTurn?.id {
            _ = interrupt(turn)
            while conversation.activeTurn?.id == turn, stopping == turn { await withCheckedContinuation { endings.append($0) } }
            guard let last = conversation.turns.last(where: { $0.id == turn })?.turn, !last.state.isActive, last.state != .unknown
            else { return .stopUnconfirmed }
        }
        giveBack()
        if let connection { close(connection, .other) }
        if let compaction = context.running { giveUpCompaction(compaction) }
        guard await departure(within: environment.timing.ending), !wasWorking || didAllLeave else { return .stopUnconfirmed }
        return isEnded ? .serviceUnavailable : nil
    }

    private func wakeEndings() {
        endings.forEach { $0.resume() }
        endings = []
    }

    // MARK: Disk

    /// What is only here. False when some of it stays here.
    func saveAll() -> Bool { isEnded || !hasUnsaved || save() }

    private func saveSoon() {
        guard saving == nil else { return }
        saveLater(environment.timing.save)
    }

    private func saveLater(_ time: Duration) {
        saving?.cancel()
        saving = Task {
            guard (try? await Task.sleep(for: time, clock: .suspending)) != nil else { return }
            save()
        }
    }

    /// Everything that is not on the disk yet. False when some of it still is not: it is tried again later, and nothing new is
    /// sent meanwhile.
    @discardableResult
    private func save() -> Bool {
        saving?.cancel()
        saving = nil
        guard !leavesDisk else { return true }
        var failure: ChatStorageError?
        if hasUnsavedConversation {
            failure = write()
            if failure == nil { hasUnsavedConversation = false }
        }
        // Before the file of the session, which has what came back until the draft does.
        if failure == nil, hasUnsavedDraft {
            do throws(ChatStorageError) {
                if let draft { try environment.store.save(draft, of: conversation) }
                hasUnsavedDraft = false
            } catch {
                failure = error
            }
        }
        if failure == nil, hasUnsavedFile {
            do throws(ChatStorageError) {
                try environment.store.save(session: file, of: conversation.record)
                hasUnsavedFile = false
            } catch {
                failure = error
            }
        }
        if (failure != nil) != isStorageFailing {
            isStorageFailing = failure != nil
            tell(.storage(isFailing: isStorageFailing))
        }
        // What somebody else changed, or took away, does not change back by waiting.
        if failure == .noPermissionOrSpace, !isEnded { saveLater(environment.timing.retry) }
        return failure == nil
    }

    private func write() -> ChatStorageError? {
        do throws(ChatStorageError) {
            try environment.store.save(&conversation)
            return nil
        } catch .outdated {
            guard reconcile() else { return .outdated }
        } catch {
            return error
        }
        do throws(ChatStorageError) {
            try environment.store.save(&conversation)
            return nil
        } catch {
            return error
        }
    }

    /// What is on the disk is not what was left there. Only when all of it is also here may this one go on: then nothing is
    /// lost. The store keeps the damaged files aside.
    private func reconcile() -> Bool {
        guard case .loaded(let disk, let recovery) = environment.store.read(key.id, in: key.workspace),
              disk.record.provider == conversation.record.provider, disk.lastSequence <= conversation.lastSequence else { return false }
        // The oldest marks leave when there are too many.
        let firstMark = conversation.compactions.first?.sequence ?? 0
        guard disk.compactions.allSatisfy({ $0.sequence < firstMark || conversation.compactions.contains($0) }) else { return false }
        let here = Dictionary(uniqueKeysWithValues: conversation.turns.map { ($0.id, $0) })
        for turn in disk.turns {
            guard let mine = here[turn.id] else { return false }
            let ids = Dictionary(mine.entries.map { ($0.sequence, $0.itemID) }, uniquingKeysWith: { one, _ in one })
            guard turn.entries.allSatisfy({ ids[$0.sequence] == $0.itemID }) else { return false }
        }
        if case .saved = disk.origin {
            guard disk.record.providerAccountId == conversation.record.providerAccountId else { return false }
            if disk.record.isTitleManual, !conversation.record.isTitleManual {
                conversation.update { $0.rename(disk.record.title) }
            }
        }
        conversation.origin = disk.origin
        let saved = Dictionary(uniqueKeysWithValues: disk.turns.map { ($0.id, $0) })
        for turn in conversation.turns where saved[turn.id] != turn || recovery.lostTurns.contains(turn.id) {
            conversation.unsavedTurns.insert(turn.id)
        }
        return true
    }

    /// The same. When the disk still has what it had, there is nothing left to write.
    private func restore(_ old: ChatContextDesk) {
        context = old
        if case .current(let disk) = environment.store.readSession(ChatSessionFile.self, of: key.id, in: key.workspace), disk == file {
            hasUnsavedFile = false
        }
        save()
    }

    /// Takes back what could not be saved. Some of it may be on the disk by now, and the next write puts this in its place.
    private func restore(_ old: ChatConversation) {
        let origin = conversation.origin
        conversation = old
        conversation.origin = origin
        hasUnsavedConversation = true
        save()
    }
}
