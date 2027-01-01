import Foundation
import NexoProtocol

extension ChatDTO.Entry {
    /// Of what is in it. An entry that changes keeps it.
    var itemID: UUID {
        switch item {
        case .message(let message): message.id
        case .activity(let activity): activity.id
        case .subagent(let child): child.id
        case .compaction(let compaction): compaction.id
        }
    }

    /// The subagent that said or did it. `nil` for what is of the chat itself.
    var parentID: UUID? {
        switch item {
        case .message(let message): message.parentID
        case .activity(let activity): activity.parentID
        // One that another one called is in the chat as the others are.
        case .subagent, .compaction: nil
        }
    }

    var turnID: UUID? {
        switch item {
        case .message(let message): message.turnID
        case .activity(let activity): activity.turnID
        case .subagent(let child): child.turnID
        case .compaction(let compaction): compaction.turnID
        }
    }
}

/// The entries of one conversation, from some point on: the one of the chat, or the one of a subagent.
struct ChatThread: Equatable, Sendable {
    private(set) var entries: [ChatDTO.Entry]
    private(set) var hasMore: Bool
    /// Of before the first one, that changed meanwhile. The page that brings them may be older than the change.
    private var ahead: [UUID: ChatDTO.Entry] = [:]
    private var places: [UUID: Int] = [:]

    init(_ page: ChatDTO.Page) {
        entries = page.entries.sorted { $0.sequence < $1.sequence }
        hasMore = page.hasMore
        index()
    }

    var first: UInt64? { entries.first?.sequence }

    mutating func apply(_ entry: ChatDTO.Entry, replacing: UUID?) {
        if let replacing, replacing != entry.itemID, let place = places[replacing] {
            entries.remove(at: place)
            index()
        }
        if let place = places[entry.itemID] {
            let isInPlace = entries[place].sequence == entry.sequence
            entries[place] = entry
            if isInPlace { return }
            entries.sort { $0.sequence < $1.sequence }
            return index()
        }
        if hasMore, let first, entry.sequence < first { return ahead[entry.itemID] = entry }
        if let last = entries.last, last.sequence > entry.sequence {
            entries.insert(entry, at: entries.firstIndex { $0.sequence > entry.sequence } ?? entries.endIndex)
            return index()
        }
        entries.append(entry)
        places[entry.itemID] = entries.count - 1
    }

    /// What is before the first one. False when it is not the page that was missing.
    @discardableResult
    mutating func prepend(_ page: ChatDTO.Page, before: UInt64?) -> Bool {
        guard hasMore, before == first else { return false }
        let older = page.entries.filter { places[$0.itemID] == nil }.map { entry in
            ahead.removeValue(forKey: entry.itemID).flatMap { $0.changedAt > entry.changedAt ? $0 : nil } ?? entry
        }
        entries = older.sorted { $0.sequence < $1.sequence } + entries
        hasMore = page.hasMore
        index()
        if !hasMore {
            let rest = ahead.values.sorted { $0.sequence < $1.sequence }
            ahead = [:]
            for entry in rest { apply(entry, replacing: nil) }
        }
        return true
    }

    /// What `old` has of before this one, when nothing is missing between the two.
    mutating func keepOlder(of old: ChatThread) {
        guard hasMore, let first, old.entries.contains(where: { $0.sequence == first }) else { return }
        entries = old.entries.filter { $0.sequence < first && places[$0.itemID] == nil } + entries
        hasMore = old.hasMore
        ahead = old.ahead
        index()
    }

    func entry(_ id: UUID) -> ChatDTO.Entry? { places[id].map { entries[$0] } }

    private mutating func index() {
        places = Dictionary(entries.enumerated().map { ($1.itemID, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

/// A chat as the service told it, and what each update changes in it. It decides nothing and asks for nothing.
struct ChatReplica: Sendable {
    enum Outcome: Equatable, Sendable {
        case applied
        /// It was already here.
        case old
        /// Something before it never came, or the service is another one. Only the whole state is good again.
        case lost
        /// The draft is another one, and the update does not say which.
        case draft(revision: UUID)
    }

    /// A question that is over, for the person to read how it ended. The service keeps none of it.
    struct Settled: Equatable, Sendable {
        let question: ChatDTO.Question
        let outcome: ChatDTO.Question.Outcome
        /// It ended because the person stopped the answer.
        let wasStopped: Bool
        let after: UInt64
    }

    let epoch: UUID
    private(set) var revision: UInt64
    private(set) var summary: ChatDTO.Summary
    private(set) var main: ChatThread
    /// The conversation of the subagent that is open.
    private(set) var child: (id: UUID, thread: ChatThread)?
    private(set) var turns: [UUID: ChatDTO.Turn]
    private(set) var turn: ChatDTO.Turn?
    private(set) var live: [ChatDTO.LiveText]
    private(set) var questions: [ChatDTO.Question]
    private(set) var settled: [Settled] = []
    private(set) var draft: ChatDTO.DraftState
    private(set) var selection: ChatDTO.SelectionState
    private(set) var capabilities: ChatDTO.Capabilities
    private(set) var connection: ChatDTO.Connection
    private(set) var continuity: ChatDTO.Continuity
    private(set) var isStorageFailing: Bool
    private(set) var recovery: ChatDTO.Recovery?
    private(set) var context: ChatDTO.Context
    /// The turns that were asked to stop. What the service says of one that is over no longer tells it.
    private(set) var stopped: Set<UUID> = []
    /// Another number when something other than a text on its way changed.
    private(set) var structure = 0

    private static let settledLimit = 64
    private static let liveLimit = 32

    init(_ snapshot: ChatDTO.Snapshot) {
        epoch = snapshot.epoch
        revision = snapshot.revision
        summary = snapshot.summary
        main = ChatThread(snapshot.page)
        turns = Dictionary(snapshot.page.turns.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        turn = snapshot.turn
        live = snapshot.live
        questions = snapshot.questions
        draft = snapshot.draft
        selection = snapshot.selection
        capabilities = snapshot.capabilities
        connection = snapshot.connection
        continuity = snapshot.continuity
        isStorageFailing = snapshot.isStorageFailing
        recovery = snapshot.recovery
        context = snapshot.context
        if let turn { know(turn) }
    }

    /// What the service does not tell again, and this window saw. `isWhole` when nothing that came before was lost.
    mutating func keep(from old: ChatReplica, isWhole: Bool) {
        guard old.summary.chat == summary.chat else { return }
        structure = old.structure + 1
        let open = Set(questions.map(\.id))
        settled = old.settled.filter { !open.contains($0.question.id) }
        stopped.formUnion(old.stopped)
        guard isWhole, old.epoch == epoch else { return }
        main.keepOlder(of: old.main)
        turns.merge(old.turns) { new, _ in new }
    }

    /// In the order in which they came.
    mutating func apply(_ update: ChatDTO.Update) -> Outcome {
        guard update.chat == summary.chat.id else { return .old }
        guard update.epoch == epoch else { return .lost }
        guard update.revision > revision else { return .old }
        // It is the last one that comes, and has the place of one that did not fit.
        if case .resync = update.change { return .lost }
        guard update.revision == revision + 1 else { return .lost }
        revision = update.revision
        if case .text(let text) = update.change {
            add(text)
            return .applied
        }
        structure += 1
        switch update.change {
        case .resync, .text: break
        case .summary(let summary): self.summary = summary
        case .turn(let turn): know(turn)
        case .entry(let entry, let replacing): take(entry, replacing)
        case .question(let question):
            if let place = questions.firstIndex(where: { $0.id == question.id }) { questions[place] = question } else {
                questions.append(question)
            }
        case .questionSettled(let id, let outcome): settle(id, outcome)
        case .selection(let selection): self.selection = selection
        case .capabilities(let capabilities): self.capabilities = capabilities
        case .connection(let connection, let continuity):
            self.connection = connection
            self.continuity = continuity
        case .draft(let revision): return .draft(revision: revision)
        case .storage(let isFailing): isStorageFailing = isFailing
        case .context(let context): self.context = context
        }
        return .applied
    }

    private mutating func know(_ new: ChatDTO.Turn) {
        turns[new.id] = new
        if new.isStopping { stopped.insert(new.id) }
        if turn == nil || turn?.id == new.id || new.startedAt >= turn?.startedAt ?? .distantPast { turn = new }
        if !new.isActive { live.removeAll { $0.turnID == new.id } }
    }

    private mutating func take(_ entry: ChatDTO.Entry, _ replacing: UUID?) {
        // All of it is here now.
        live.removeAll { $0.messageID == entry.itemID || $0.messageID == replacing }
        guard let parent = entry.parentID else { return main.apply(entry, replacing: replacing) }
        if child?.id == parent { child?.thread.apply(entry, replacing: replacing) }
    }

    private mutating func add(_ piece: ChatDTO.LiveText) {
        // One that came late for a message that is already whole.
        guard main.entry(piece.messageID) == nil, child?.thread.entry(piece.messageID) == nil else { return }
        if let place = live.firstIndex(where: { $0.messageID == piece.messageID }) {
            live[place].text += piece.text
            live[place].isCut = live[place].isCut || piece.isCut
        } else if live.count < Self.liveLimit {
            live.append(piece)
        }
    }

    private mutating func settle(_ id: UUID, _ outcome: ChatDTO.Question.Outcome) {
        guard let place = questions.firstIndex(where: { $0.id == id }) else { return }
        let question = questions.remove(at: place)
        settled.append(Settled(
            question: question, outcome: outcome, wasStopped: stopped.contains(question.turnID), after: main.entries.last?.sequence ?? 0
        ))
        if settled.count > Self.settledLimit { settled.removeFirst() }
    }

    // MARK: What the window learns from an answer

    /// The draft is the one that this window wrote.
    mutating func saved(_ draft: ChatDTO.Draft?, revision: UUID) { self.draft = ChatDTO.DraftState(revision: revision, draft: draft) }

    /// The answer may come after an update that is newer than it, and so it only counts when it is of something else.
    mutating func selected(_ selection: ChatDTO.SelectionState, instead old: UUID) {
        guard self.selection.revision == old else { return }
        self.selection = selection
        structure += 1
    }

    /// False when it is not the page that was missing.
    mutating func prepend(_ page: ChatDTO.Page, before: UInt64?, of parent: UUID?) -> Bool {
        if let parent {
            guard child?.id == parent, child?.thread.prepend(page, before: before) == true else { return false }
        } else {
            guard main.prepend(page, before: before) else { return false }
        }
        turns.merge(page.turns) { known, _ in known }
        structure += 1
        return true
    }

    mutating func open(_ id: UUID, _ page: ChatDTO.Page) {
        child = (id, ChatThread(page))
        turns.merge(page.turns) { known, _ in known }
        structure += 1
    }

    mutating func closeChild() {
        guard child != nil else { return }
        child = nil
        structure += 1
    }

    // MARK: Looking

    /// In the order in which they started.
    var subagents: [ChatDTO.Subagent] {
        main.entries.compactMap { if case .subagent(let child) = $0.item { child } else { nil } }
    }

    func subagent(_ id: UUID) -> ChatDTO.Subagent? {
        if case .subagent(let child)? = main.entry(id)?.item { child } else { nil }
    }

    var activeTurn: ChatDTO.Turn? { turn.flatMap { $0.isActive ? $0 : nil } }

    /// Whether this message is already in the chat, or waits there for a compaction.
    func has(message id: UUID) -> Bool { main.entry(id) != nil || context.waiting?.message.id == id }
}

extension ChatDTO.Turn {
    var isActive: Bool {
        switch state {
        case .submitted, .accepted, .running: true
        case .completed, .interrupted, .failed, .unknown: false
        }
    }
}

extension ChatDTO.Subagent {
    /// As the CLI last said. Nobody knows of it after the chat has nothing going on.
    var isWorking: Bool {
        switch state {
        case .pending, .running, .waiting: true
        case .unknown, .idle, .completed, .failed, .stopped: false
        }
    }
}

private extension Dictionary where Key == UUID, Value == ChatDTO.Turn {
    mutating func merge(_ turns: [ChatDTO.Turn], _ choose: (ChatDTO.Turn, ChatDTO.Turn) -> ChatDTO.Turn) {
        merge(turns.map { ($0.id, $0) }, uniquingKeysWith: choose)
    }
}
