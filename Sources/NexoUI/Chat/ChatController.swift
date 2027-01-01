import Foundation
import NexoProtocol

/// How the window stands with the service.
enum ChatLink: Equatable, Sendable {
    case connected, connecting, noService, otherVersion

    /// Why nothing can be sent. The window already says it in its own notice, and the field says it again.
    var problem: String? {
        switch self {
        case .connected: nil
        case .connecting: "Reconectando ao serviço do Nexo…"
        case .noService: "O serviço do Nexo não está respondendo."
        case .otherVersion: "O serviço do Nexo é de outra versão."
        }
    }
}

/// One chat that is open in the window. It turns what the service says into a `ChatViewState`, and what the person does on the
/// screen into requests. A message goes out once: what nobody confirmed is looked for in the chat, and never sent again by itself.
@MainActor
final class ChatController {
    typealias Ask = @MainActor (ChatRequest) async throws -> ChatReply

    struct Timing {
        var clock: any Clock<Duration> = ContinuousClock()
        /// After the last letter, before the draft goes to the service.
        var draftPause = Duration.milliseconds(300)
        /// Between one state of the screen and the next. An agent writes faster than anybody reads.
        var frame = Duration.milliseconds(33)
        var now: () -> Date = { Date() }
    }

    let chat: ChatDTO.Reference
    private(set) var summary: ChatDTO.Summary
    private(set) var state: ChatViewState
    private(set) var replica: ChatReplica?
    private(set) var offers = ChatOffers()
    var scene: ChatScene { didSet { if scene != oldValue { publish() } } }
    /// Below the title of an empty chat.
    var place = "" { didSet { if place != oldValue { publish() } } }
    /// Nothing was said yet, and another agent can take the place of this one.
    var canChangeAgent = false { didSet { if canChangeAgent != oldValue { publish() } } }

    var onChange: (() -> Void)?
    var onSummary: ((ChatDTO.Summary) -> Void)?
    /// It was deleted, here or in another window.
    var onGone: (() -> Void)?
    /// The person chose a model of another agent in an empty chat.
    var onChangeAgent: ((ChatDTO.Provider, ChatModelChoice) -> Void)?
    /// What is of the window, and not of the chat: to choose a file, to open another chat or the settings.
    var onScreen: ((ChatScreenAction) -> Void)?

    private let ask: Ask
    private let timing: Timing
    private var link = ChatLink.connecting
    private var isClosed = false
    private var isClosing = false

    /// Of the connection. What was asked of another one says nothing of this.
    private var session = 0

    // The state of the service.
    /// Of the last request for the state. What an older one answers says nothing anymore.
    private var attempt = 0
    private var isAttaching = false
    /// What came while the state was on its way. It may come before it, and be newer.
    private var early: [ChatDTO.Update] = []
    private static let earlyLimit = 8192
    private var earlyOverflowed = false
    private var failure: String?
    private var accountsFailure: String?
    private var isLoadingOlder = false

    // The field.
    private var written = ChatComposerState()
    private var version = 0
    private var draftID = UUID()
    /// What the service has of it, as far as this window knows.
    private var base = ChatComposerState()
    /// What was last sent to be saved, while nobody knows if it was.
    private var outgoing: ChatComposerState?
    private var files: [ChatDTO.Attachment] = []
    private var saving: Task<Void, Never>?
    private var saveTimer: Task<Void, Never>?
    /// The revisions that are of this window.
    private var ownRevisions: [UUID] = []
    /// One that came while a draft was being saved, and may be of it.
    private var announced: UUID?

    // What was asked for and has no answer.
    private var sending: (message: ChatDTO.Draft, isInFlight: Bool, isFromField: Bool, number: Int)?
    private var sendings = 0
    /// The draft of this message leaves the service by itself.
    private var leaving: UUID?
    private var answering: [UUID: String] = [:]
    private var stopping: UUID?
    private var requested: ChatPermissionChoice?
    private var isAskingToCompact = false
    /// The message that waits for a compaction. It comes back to the field with the same name.
    private var held: UUID?
    private var isChoosing = false
    private var permissionFailure: String?
    /// Why the last thing that the person asked for did not happen.
    private var problem: String?

    private var mentionResults: ChatMentionResults?
    private var made: (structure: Int, scene: ChatScene, items: [ChatItem])?
    private var frame: Task<Void, Never>?
    private var isPending = false

    init(_ summary: ChatDTO.Summary, scene: ChatScene, timing: Timing = Timing(), ask: @escaping Ask) {
        chat = summary.chat
        self.summary = summary
        self.scene = scene
        self.timing = timing
        self.ask = ask
        state = ChatViewState(agent: scene.agent)
        state.unavailable = ChatLink.connecting.problem
    }

    // MARK: The service

    /// Each connection starts with the whole state again.
    func linkChanged(to link: ChatLink) {
        guard link != self.link, !isClosed, !isClosing else { return }
        self.link = link
        session += 1
        attempt += 1
        isAttaching = false
        answering = [:]
        stopping = nil
        requested = nil
        isAskingToCompact = false
        isChoosing = false
        isLoadingOlder = false
        accountsFailure = nil
        sending?.isInFlight = false
        if link == .connected {
            attach(isWhole: false)
            loadOffers()
        }
        publish()
    }

    /// The person wants to try again what did not open.
    func reload() {
        guard link == .connected, !isAttaching else { return }
        failure = nil
        accountsFailure = nil
        attach(isWhole: false)
        loadOffers()
        publish()
    }

    /// `isWhole` when no update was lost since the last state.
    private func attach(isWhole: Bool) {
        guard link == .connected, !isClosed else { return }
        attempt += 1
        let attempt = attempt
        isAttaching = true
        early = []
        Task { [weak self, ask, chat] in
            let reply = try? await ask(.attach(chat))
            guard let self, attempt == self.attempt, !isClosed else { return }
            isAttaching = false
            switch reply {
            case .snapshot(let snapshot): take(snapshot, isWhole: isWhole)
            case .refused(.unknownChat): gone()
            case .refused(let refusal): failure = ChatTexts.refusal(refusal, scene.agent)
            default: failure = "O Nexo não conseguiu abrir este chat."
            }
            publish()
        }
    }

    private func gone() {
        isClosed = true
        saveTimer?.cancel()
        onGone?()
    }

    func receive(_ update: ChatDTO.Update) {
        guard update.chat == chat.id, !isClosed, !isClosing, link == .connected else { return }
        if isAttaching {
            if early.count < Self.earlyLimit {
                early.append(update)
            } else {
                early.removeAll(keepingCapacity: true)
                earlyOverflowed = true
            }
        }
        guard var replica else { return }
        // Only one copy of it, or each letter would cost the whole conversation.
        self.replica = nil
        let outcome = replica.apply(update)
        self.replica = replica
        switch outcome {
        case .old: return
        case .applied: applied(update.change)
        case .lost: if !isAttaching { attach(isWhole: false) }
        case .draft(let revision): draftMoved(to: revision)
        }
        changed()
    }

    private func applied(_ change: ChatDTO.Update.Change) {
        switch change {
        case .summary(let summary): know(summary)
        case .questionSettled(let id, _): answering[id] = nil
        case .turn(let turn): if !turn.isActive, stopping == turn.id { stopping = nil }
        case .entry(let entry, _): if entry.itemID == draftID { arrived(entry) }
        case .context(let context): know(context)
        default: break
        }
    }

    /// What was in the field again had gone out after all.
    private func arrived(_ entry: ChatDTO.Entry) {
        guard case .message(let message) = entry.item else { return }
        draftID = UUID()
        leaving = message.id
        problem = nil
        let sent = ChatDTO.Draft(text: message.text, mentions: message.mentions, attachments: message.attachments)
        if written.isSame(as: ChatComposerState(sent)) { put(ChatComposerState()) }
        saveSoon()
    }

    private func know(_ context: ChatDTO.Context) {
        let waiting = context.waiting?.message.id
        // It went to the agent, or is the draft again.
        if let held, held != waiting, leaving == held { leaving = nil }
        held = waiting
    }

    private func know(_ summary: ChatDTO.Summary) {
        guard summary != self.summary else { return }
        self.summary = summary
        onSummary?(summary)
    }

    private func take(_ snapshot: ChatDTO.Snapshot, isWhole: Bool) {
        guard snapshot.summary.chat == chat else { return }
        failure = nil
        var new = ChatReplica(snapshot)
        if let replica { new.keep(from: replica, isWhole: isWhole) }
        var isLost = false, moved: UUID?
        for update in early {
            switch new.apply(update) {
            case .lost: isLost = true
            case .draft(let revision): moved = revision
            case .applied, .old: break
            }
            if isLost { break }
        }
        early = []
        let needsResync = earlyOverflowed
        earlyOverflowed = false
        know(new.context)
        var draft = snapshot.draft
        // One of this window that is newer than the state.
        if let moved, let own = replica?.draft, own.revision == moved { draft = own }
        // It is on its way to the conversation, and would be in the field again.
        if let id = draft.draft?.id, id == leaving || sending?.isInFlight == true && id == sending?.message.id { draft.draft = nil }
        replica = new
        replica?.saved(draft.draft ?? snapshot.draft.draft.flatMap { $0.id == leaving ? $0 : nil }, revision: draft.revision)
        know(new.summary)
        takeDraft(draft)
        settleSending()
        let open = Set(new.questions.map(\.id))
        answering = answering.filter { open.contains($0.key) }
        if needsResync { attach(isWhole: false) }
        else if isLost { attach(isWhole: false) } else if let moved { draftMoved(to: moved) }
        chooseAccount()
    }

    /// What is before the first entry.
    func loadOlder() {
        guard let first = replica?.main.first, replica?.main.hasMore == true, !isLoadingOlder, link == .connected else { return }
        isLoadingOlder = true
        let session = session
        Task { [weak self, ask, chat] in
            let reply = try? await ask(.page(chat, before: first, limit: ChatDTO.Limits.pageEntries, parent: nil))
            guard let self, isCurrent(session) else { return }
            isLoadingOlder = false
            guard case .page(let page)? = reply, replica?.prepend(page, before: first, of: nil) == true else { return }
            publish()
        }
    }

    /// The chat goes on. What was written is saved first.
    func close() async {
        guard !isClosed, !isClosing else { return }
        isClosing = true
        frame?.cancel()
        saveTimer?.cancel()
        _ = await saveDraft()
        isClosed = true
        isClosing = false
        session += 1
        attempt += 1
        if link == .connected { _ = try? await ask(.detach(chat)) }
    }

    // MARK: The draft

    private func takeDraft(_ draft: ChatDTO.DraftState) {
        let theirs = ChatComposerState(draft.draft)
        let known = Set(files.map(\.id))
        files += draft.draft?.attachments.filter { !known.contains($0.id) } ?? []
        remember(draft.revision)
        // It got there, and the answer is late or lost.
        if let outgoing, theirs.isSame(as: outgoing) { base = theirs }
        let merged = ChatComposerState.merged(base: base, mine: written, theirs: theirs)
        if let id = draft.draft?.id { draftID = id } else if replica?.has(message: draftID) == true { draftID = UUID() }
        base = theirs
        put(merged)
        saveSoon()
    }

    /// In the field, in the place of what is there.
    private func put(_ text: ChatComposerState) {
        guard !text.isSame(as: written) else { return }
        written = text
        version += 1
    }

    private func draftMoved(to revision: UUID) {
        guard !ownRevisions.contains(revision) else { return }
        if let leaving, replica?.draft.draft?.id == leaving {
            self.leaving = nil
            replica?.saved(nil, revision: revision)
            remember(revision)
            base = ChatComposerState()
            return saveSoon()
        }
        // The answer to the save says if it is of this window.
        if saving != nil { return announced = revision }
        if !isAttaching { attach(isWhole: true) }
    }

    private func remember(_ revision: UUID) {
        ownRevisions.append(revision)
        if ownRevisions.count > 16 { ownRevisions.removeFirst() }
    }

    private var isDirty: Bool { !written.isSame(as: base) }

    private func saveSoon() {
        saveTimer?.cancel()
        guard isDirty, sending == nil else { return }
        saveTimer = Task { [weak self, timing] in
            do { try await timing.clock.sleep(for: timing.draftPause) } catch { return }
            await self?.saveNow()
        }
    }

    /// What is in the field is in the service. False when it could not get there.
    func saveDraft() async -> Bool {
        saveTimer?.cancel()
        // What is typed while one goes out is for the next.
        for _ in 0..<3 where isDirty { await saveNow() }
        return !isDirty
    }

    private func saveNow() async {
        if let saving { return await saving.value }
        guard isDirty, sending == nil, link == .connected, !isClosed, !isAttaching, replica != nil else { return }
        let task = Task { await save() }
        saving = task
        await task.value
    }

    private func save() async {
        guard let revision = replica?.draft.revision else { return saving = nil }
        let text = written, draft = text.isEmpty ? nil : text.draft(draftID, files: files), session = session
        outgoing = text
        let reply = try? await ask(.saveDraft(chat, draft, expecting: revision))
        saving = nil
        // Of another connection: the state of the new one says what the service has.
        guard isCurrent(session) else { return }
        if reply != nil { outgoing = nil }
        switch reply {
        case .draftSaved(let revision):
            remember(revision)
            replica?.saved(draft, revision: revision)
            base = text
            if let announced, !ownRevisions.contains(announced) { attach(isWhole: true) }
            saveSoon()
        case .refused(.outdated): if !isAttaching { attach(isWhole: true) }
        case .refused(.alreadySent):
            draftID = UUID()
            saveSoon()
        // It stays here, and goes with the next letter.
        default: break
        }
        announced = nil
    }

    // MARK: What the person does

    func act(_ action: ChatScreenAction) {
        switch action {
        case .draftChanged(let new): edit(new)
        case .send(let message, let version): send(message, version: version)
        case .stop: stop()
        case .answer(let request, let option): answer(request, option)
        case .retry(let item): retry(item)
        case .notice(let item, let button):
            switch button {
            case ChatNotice.Button.retry: retry(item)
            case ChatNotice.Button.compact: compact()
            default: break
            }
        case .loadOlder: return loadOlder()
        case .compact: compact()
        case .cancelWaiting: cancelWaiting()
        case .removeAttachment(let id):
            written.attachments.removeAll { $0.id == id }
            saveSoon()
        case .choose(let choice): choose(choice)
        case .setFavorite(let key, let isOn): setFavorite(key, isOn)
        case .setPermission(let permission): setPermission(permission)
        case .refused(let refusal):
            problem = switch refusal {
            case .textTooLong: "O texto é grande demais para uma mensagem."
            case .tooManyMentions: "Cabem \(ChatComposerState.mentionLimit) menções em uma mensagem."
            }
        case .endMentionSearch:
            mentionResults = nil
            onScreen?(action)
        // No version of a CLI has a proven way to go back.
        case .editFrom: return
        case .openMention, .openAttachment, .openWaiting, .findMentions, .chooseAttachments, .addAccount, .openPermissionSettings:
            return onScreen?(action) ?? ()
        }
        publish()
    }

    private func edit(_ new: ChatComposerState) {
        written.text = new.text
        written.mentions = new.mentions
        problem = nil
        saveSoon()
    }

    /// The results are of the search that is open.
    func show(_ results: ChatMentionResults?) {
        mentionResults = results
        publish()
    }

    /// Before what the person already wrote here, as from a chat that gave its place to this one.
    func carry(_ text: ChatComposerState) {
        guard !text.isEmpty else { return }
        var text = text
        // The copies of the files are of the other chat.
        text.attachments = []
        if !written.isEmpty {
            text.takeBack(ChatPersonMessage(text: written.text, mentions: written.mentions, attachments: written.attachments))
        }
        put(text)
        saveSoon()
        publish()
    }

    // MARK: Sending

    private func send(_ message: ChatComposerState, version: Int) {
        guard version == self.version, sending == nil, replica != nil, link == .connected else { return }
        var message = message
        message.attachments = written.attachments
        guard message.block == nil, unavailable == nil, !work.holdsSending, replica?.context.waiting == nil else { return }
        let draft = message.draft(draftID, files: files)
        written = ChatComposerState()
        self.version += 1
        draftID = UUID()
        leaving = draft.id
        deliver(draft, isFromField: true)
    }

    private func deliver(_ message: ChatDTO.Draft, isFromField: Bool) {
        saveTimer?.cancel()
        sendings += 1
        let number = sendings
        sending = (message, true, isFromField, number)
        problem = nil
        Task { [weak self, ask, chat] in
            // A draft that is on its way would take the place of this one.
            await self?.saving?.value
            // With another connection it is in the field again, and the person decides.
            guard let self, sending?.number == number, sending?.isInFlight == true else { return }
            let reply = try? await ask(.send(chat, message))
            guard !isClosed, sending?.number == number else { return }
            switch reply {
            case .sent, .waiting:
                sending = nil
                if isFromField { base = ChatComposerState() }
                saveSoon()
                giveName(after: message)
            case .refused(let refusal):
                sending = nil
                if isFromField { bringBack(message) }
                problem = "A mensagem não foi enviada. \(ChatTexts.refusal(refusal, scene.agent))"
                if refusal == .unknownChat { gone() }
            default:
                // Nobody knows if it got there. The chat itself says it.
                sending?.isInFlight = false
                if link == .connected, !isAttaching { attach(isWhole: true) }
            }
            publish()
        }
    }

    /// The service names a chat after the first words. Without any, it would be a conversation that no list can tell.
    private func giveName(after message: ChatDTO.Draft) {
        guard summary.title.isEmpty, message.text.allSatisfy(\.isWhitespace) else { return }
        let mention = message.mentions.first.map { ChatMentionChip($0).name }
        let name = ChatPlainText.line(message.attachments.first?.name ?? mention ?? "", limit: 60)
        guard !name.isEmpty else { return }
        Task { [ask, chat] in _ = try? await ask(.rename(chat, title: name)) }
    }

    /// Nothing was ever said or written here. Only with the state of the chat at hand.
    var isBlank: Bool {
        guard let replica, sending == nil else { return false }
        return replica.main.entries.isEmpty && !replica.main.hasMore && replica.turn == nil && replica.context.waiting == nil
            && !replica.summary.isActive && written.isEmpty && (replica.draft.draft.map { ChatComposerState($0).isEmpty } ?? true)
    }

    /// Nothing was said yet, whatever is in the field.
    var isNew: Bool { replica.map { $0.main.entries.isEmpty && !$0.main.hasMore && sending == nil } ?? summary.title.isEmpty }

    /// What is in the field now.
    var draftText: ChatComposerState { written }

    /// To the field, before what was written there meanwhile. It is the same message, so that sending it twice is sending it once.
    private func bringBack(_ message: ChatDTO.Draft) {
        leaving = nil
        draftID = message.id
        var text = ChatComposerState(message)
        text.takeBack(ChatPersonMessage(text: written.text, mentions: written.mentions, attachments: written.attachments))
        if written.isEmpty { text = ChatComposerState(message) }
        put(text)
        saveSoon()
    }

    /// With the state of the chat at hand, of a message that had no answer.
    private func settleSending() {
        guard let sending, !sending.isInFlight, let replica else { return }
        self.sending = nil
        guard !replica.has(message: sending.message.id) else {
            leaving = nil
            return saveSoon()
        }
        guard sending.isFromField else { return problem = "A mensagem não foi enviada." }
        // It may have come back with the draft already.
        if replica.draft.draft?.id == sending.message.id { leaving = nil } else { bringBack(sending.message) }
        problem = "A mensagem não foi enviada. Ela voltou para o campo."
    }

    /// The person asked for it, and it is a new message: the one before stays where it is.
    private func retry(_ item: String) {
        problem = nil
        if item == ChatTranslation.compactionID { return compact() }
        guard let replica, sending == nil, link == .connected else { return }
        let turn = ChatTranslation.turn(ofEnd: item).flatMap { replica.turns[$0] }
        if let turn, turn.state == .unknown { return resume() }
        guard let id = turn?.messageID ?? UUID(uuidString: item), case .message(let message)? = replica.main.entry(id)?.item,
              message.role == .user, unavailable == nil, !work.holdsSending else { return }
        deliver(ChatDTO.Draft(
            text: message.text, mentions: message.mentions.map { ChatDTO.Mention(target: $0.target, utf16Offset: $0.utf16Offset) },
            attachments: message.attachments
        ), isFromField: false)
    }

    /// Asks the CLI how the last turn ended. Nothing is sent.
    private func resume() {
        request(.resume(chat)) { reply in if case .done = reply { true } else { false } }
    }

    /// For what only has to work or say why it did not.
    private func request(
        _ request: ChatRequest, isDone: @escaping (ChatReply) -> Bool, otherwise: @escaping (ChatController) -> Void = { _ in }
    ) {
        problem = nil
        let currentSession = session
        Task { [weak self, ask] in
            let reply = try? await ask(request)
            guard let self, isCurrent(currentSession) else { return }
            if let reply, isDone(reply) { return publish() }
            otherwise(self)
            if case .refused(let refusal)? = reply { problem = ChatTexts.refusal(refusal, scene.agent) }
            publish()
        }
    }

    // MARK: While the agent works

    private func stop() {
        guard let turn = replica?.activeTurn, !turn.isStopping, stopping != turn.id, link == .connected else { return }
        stopping = turn.id
        request(.interrupt(chat, turn: turn.id)) { reply in
            if case .done = reply { true } else { false }
        } otherwise: { $0.stopping = nil }
    }

    private func answer(_ item: String, _ option: String) {
        guard let id = UUID(uuidString: item), let question = replica?.questions.first(where: { $0.id == id }), question.answer == nil,
              answering[id] == nil, question.options.contains(where: { $0.id == option }), link == .connected else { return }
        answering[id] = option
        request(.permissionReply(chat, turn: question.turnID, question: id, option: option)) { reply in
            if case .answered = reply { true } else { false }
        } otherwise: { $0.answering[id] = nil }
    }

    // MARK: Context

    /// A new request each time that the person asks. One without an answer is not repeated: the chat itself says how it is.
    private func compact() {
        guard let replica, replica.capabilities.compacts, replica.activeTurn == nil, replica.context.compaction?.state != .running,
              !isAskingToCompact, sending == nil, link == .connected else { return }
        isAskingToCompact = true
        request(.compact(chat, operation: UUID())) { [weak self] reply in
            self?.isAskingToCompact = false
            if case .context = reply { return true } else { return false }
        } otherwise: { $0.isAskingToCompact = false }
    }

    private func cancelWaiting() {
        guard let waiting = replica?.context.waiting, link == .connected else { return }
        request(.cancelWaiting(chat, message: waiting.message.id, expecting: waiting.revision)) { [weak self] reply in
            // The draft is another one now, and the service tells which when it is asked.
            guard case .draftSaved = reply else { return false }
            if let self, !isAttaching { attach(isWhole: true) }
            return true
        }
    }

    // MARK: Attachments

    /// The service makes a copy of each one. The ones that it refuses stay out, and the reason is on the screen.
    func attach(files chosen: [(path: String, mediaType: String)]) async {
        problem = nil
        let currentSession = session
        for file in chosen {
            guard link == .connected, !isClosed else { return }
            guard written.attachments.count < ChatComposerState.attachmentLimit else {
                problem = "Cabem \(ChatComposerState.attachmentLimit) anexos em uma mensagem."
                break
            }
            let reply = try? await ask(.attachFile(chat, path: file.path, mediaType: file.mediaType))
            guard isCurrent(currentSession) else { return }
            switch reply {
            case .attached(let attachment):
                files.append(attachment)
                written.attachments.append(ChatAttachedFile(attachment))
            case .refused(let refusal): problem = ChatTexts.refusal(refusal, scene.agent)
            default: problem = "O Nexo não conseguiu anexar o arquivo."
            }
            publish()
        }
        saveSoon()
        publish()
    }

    // MARK: Accounts and choices

    private func loadOffers() {
        let session = session
        Task { [weak self, ask] in
            guard let self, isCurrent(session) else { return }
            let reply: ChatReply
            do {
                reply = try await ask(.accounts(nil))
            } catch {
                guard isCurrent(session) else { return }
                accountsFailure = "Não foi possível ler as contas do Chat. Tente novamente."
                publish()
                return
            }
            guard isCurrent(session) else { return }
            guard case .accounts(let accounts) = reply else {
                accountsFailure = "Não foi possível ler as contas do Chat. Tente novamente."
                publish()
                return
            }
            accountsFailure = nil
            offers.accounts = accounts
            publish()
            let desired = self.replica?.selection.desired?.accountID
            let wanted = accounts.accounts.filter {
                $0.isEnabled || $0.id == desired || (desired == nil && $0.provider == self.summary.provider)
            }
            for account in wanted where canChangeAgent || account.provider == summary.provider {
                let reply = try? await ask(.catalog(account: account.id, refresh: false))
                guard isCurrent(session) else { return }
                switch reply {
                case .catalog(let catalog): offers.catalogs[account.id] = .ready(catalog)
                case .catalogUnavailable(let problem): offers.catalogs[account.id] = .unavailable(problem)
                default: continue
                }
                chooseAccount()
                publish()
                guard case .ready? = offers.catalogs[account.id],
                      case .accountUsage(let usage)? = try? await ask(.accountUsage(account.id, refresh: false)) else { continue }
                guard isCurrent(session) else { return }
                offers.usage[account.id] = usage
                publish()
            }
        }
    }

    private func isCurrent(_ session: Int) -> Bool { !isClosed && session == self.session }

    /// The model that the person chose in the chat that this one took the place of.
    var firstChoice: ChatModelChoice?

    /// A chat that never had one starts with the first account that works, and by asking for permission.
    private func chooseAccount() {
        if let choice = firstChoice, replica != nil, !isChoosing, offers.catalog(UUID(uuidString: choice.key.account)) != nil {
            firstChoice = nil
            return choose(choice)
        }
        guard let replica, replica.selection.desired == nil, replica.main.entries.isEmpty, !isChoosing,
              let account = offers.accounts?.accounts.first(where: {
                  $0.isEnabled && $0.provider == summary.provider && offers.catalog($0.id) != nil
              }) else { return }
        let proven = offers.catalog(account.id)?.permissions ?? []
        let usual = offers.accounts?.defaultPermission ?? .ask
        // Full access is only for who asks for it in each chat.
        let permission: ChatDTO.Permission = usual != .fullAccess && proven.contains(usual) ? usual : .ask
        select(ChatDTO.Selection(accountID: account.id, permission: permission))
    }

    private func choose(_ choice: ChatModelChoice) {
        guard let replica, let account = UUID(uuidString: choice.key.account) else { return }
        let provider = offers.accounts?.accounts.first { $0.id == account }?.provider
        if let provider, provider != summary.provider { return onChangeAgent?(provider, choice) ?? () }
        guard let wanted = ChatTranslation.selection(choice, after: replica.selection.desired), wanted != replica.selection.desired else { return }
        select(wanted)
    }

    private func setPermission(_ permission: ChatPermissionChoice) {
        permissionFailure = nil
        guard let desired = replica?.selection.desired else { return }
        guard permission != desired.permission.choice || replica?.selection.status == .rejected else { return }
        var wanted = desired
        wanted.permission = ChatDTO.Permission(permission)
        // The menu asked about full access before it told it here.
        select(wanted, isFullAccessConfirmed: permission == .full, permission: permission)
    }

    private func select(_ wanted: ChatDTO.Selection, isFullAccessConfirmed: Bool = false, permission: ChatPermissionChoice? = nil) {
        guard let revision = replica?.selection.revision, link == .connected, !isChoosing else { return }
        let currentSession = session
        isChoosing = true
        requested = permission
        problem = nil
        let request = ChatRequest.select(
            chat, wanted, operation: UUID(), expecting: revision, isFullAccessConfirmed: isFullAccessConfirmed
        )
        Task { [weak self, ask] in
            let reply = try? await ask(request)
            guard let self, isCurrent(currentSession) else { return }
            isChoosing = false
            requested = nil
            switch reply {
            case .selection(let selection): replica?.selected(selection, instead: revision)
            case .refused(let refusal):
                let text = ChatTexts.refusal(refusal, scene.agent)
                if permission == nil { problem = text } else { permissionFailure = text }
            default: break
            }
            publish()
        }
    }

    private func setFavorite(_ key: ChatModelKey, _ isOn: Bool) {
        guard let accounts = offers.accounts, let account = UUID(uuidString: key.account), key.model != ChatTranslation.defaultModel
        else { return }
        let change = ChatDTO.AccountChange(
            operation: UUID(), expecting: accounts.revision, kind: .favorite(.init(accountID: account, model: key.model), isOn: isOn)
        )
        request(.accounts(change)) { [weak self] reply in
            guard case .accounts(let accounts) = reply else { return false }
            self?.offers.accounts = accounts
            return true
        } otherwise: { $0.loadOffers() }
    }

    // MARK: The screen

    private func changed() {
        guard frame == nil else { return isPending = true }
        publish()
        frame = Task { [weak self, timing] in
            do { try await timing.clock.sleep(for: timing.frame) } catch { return }
            guard let self else { return }
            frame = nil
            guard isPending else { return }
            isPending = false
            changed()
        }
    }

    private var work: ChatWork {
        replica.map { ChatTranslation.work($0, isStopping: stopping != nil && stopping == $0.activeTurn?.id) } ?? .idle
    }

    private var unavailable: String? {
        if let problem = link.problem { return problem }
        if let failure { return failure }
        if let accountsFailure { return accountsFailure }
        guard let replica else { return "Abrindo o chat…" }
        if replica.isStorageFailing { return "O Nexo não consegue salvar este chat. Libere espaço no Mac para enviar." }
        guard let account = replica.selection.desired?.accountID else {
            guard let accounts = offers.accounts else { return "Lendo as contas…" }
            let own = accounts.accounts.filter { $0.provider == summary.provider && $0.isEnabled }
            guard let first = own.first else { return "Conecte o \(scene.agent.displayName) ao Chat para enviar." }
            return ChatTexts.problem(offers.problem(first.id), scene.agent) ?? "Escolha um modelo para enviar."
        }
        return ChatTexts.problem(offers.problem(account), scene.agent)
    }

    private func items(_ replica: ChatReplica) -> [ChatItem] {
        if made?.structure != replica.structure || made?.scene != scene {
            made = (replica.structure, scene, ChatTranslation.items(replica, scene))
        }
        return (made?.items ?? []) + ChatTranslation.liveItems(replica, scene, answering: answering)
    }

    private func publish() {
        var new = ChatViewState(agent: scene.agent, place: place)
        if let replica {
            new.items = items(replica)
            let isFixed = !replica.main.entries.isEmpty || sending != nil
            new.models = ChatTranslation.models(
                offers, replica.selection.desired,
                providers: canChangeAgent ? [.claudeCode, .codex, .antigravity] : [summary.provider], isFixed: isFixed, now: timing.now()
            )
            new.permission = ChatTranslation.permission(replica, offers, requested: requested, failure: permissionFailure)
            new.context = ChatTranslation.context(replica, scene, isAsked: isAskingToCompact)
            new.hasWaiting = replica.context.waiting != nil
            new.hasOlder = replica.main.hasMore
            new.items += [ChatTranslation.compaction(replica), ChatTranslation.waiting(replica)].compactMap(\.self)
            if let sending, !replica.has(message: sending.message.id) {
                let text = ChatComposerState(sending.message)
                new.items.append(ChatItem(id: sending.message.id.uuidString, body: .person(ChatPersonMessage(
                    text: text.text, mentions: text.mentions, attachments: text.attachments, delivery: .sending
                ))))
            }
        }
        if let problem {
            new.items.append(ChatItem(id: "problem", body: .notice(ChatNotice(kind: .failure, title: problem))))
        }
        new.work = work
        new.composer = written
        new.composerVersion = version
        new.mentionResults = mentionResults
        new.unavailable = unavailable ?? (sending == nil ? nil : "Enviando a mensagem anterior…")
        guard new != state else { return }
        state = new
        onChange?()
    }
}
