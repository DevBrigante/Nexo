import Foundation
import NexoProcess
import NexoProtocol

/// Who is on one side of a wire: one process of one agent, in one opening of its terminal.
struct WireParty: Hashable, Sendable {
    let who: HandoffAsker
    let agent: Agent

    var end: WireEnd { WireEnd(terminal: who.terminal, agent: agent) }
    /// Whether there is a way to tell it that something waits for it.
    var receives: Bool { agent != .antigravity }
}

/// The wires and what goes by in them. It only decides: who waits, and how a question gets to an agent, is up to `ServiceCore`.
///
/// Everything in a wire is of two processes that the person connected, and is gone with either of them. Without a window it stays, and
/// nothing goes by in it. The groups are in `GroupDesk.swift`, and share the queue of each agent. Nothing is ever sent again by itself,
/// and nothing is written anywhere.
final class WireDesk {
    struct Limits: Sendable {
        var wires = 32
        /// Of the questions that wait for the same agent. The ones that a pause holds only count in their own wire or group.
        var waiting = 5
        /// Messages that go by in a wire or in a group, questions and answers, without the person. A question counts when it goes, so
        /// that what waited for the end of a pause also gets to the next one.
        var row = 10
        /// Of a question, since it was asked, until its answer.
        var time = Duration.seconds(30 * 60)
        /// What is kept of the ones that are over, in each wire and in each group.
        var kept = 50
        var keptBytes = 1 << 20
        /// Groups that are over and whose conversation is kept, in each project.
        var ended = 16
        /// For each terminal, so that an agent that does not stop leaves the others alone.
        var requests = 60
        var requestPeriod = Duration.seconds(60)
    }

    /// What changed, for the windows and for who waits.
    enum News: Equatable, Sendable {
        case wire(LiveWire)
        case ended(UUID, WireEnding, questions: [UUID])
        case question(AgentQuestion)
        case group(LiveGroup)
        case groupEnded(EndedGroup, questions: [UUID])
        case groupErased(UUID)
        case groupQuestion(GroupQuestion)
    }

    /// Someone on the other side, as seen from one of the two.
    struct Other: Equatable, Sendable {
        /// Of the wire, or of the place of that one in the group.
        let id: UUID
        let party: WireParty
        let mayAsk: Bool, mayBeAsked: Bool
        /// How it was then, when it is about a question of a group.
        var speaker: GroupSpeaker?
    }

    private struct Line {
        var wire: Wire
        let first: WireParty, second: WireParty
        /// Since the person last did something.
        var row = 0
        /// In the order they were asked.
        var questions: [UUID] = []
        var lastNumber = 0

        func has(_ who: HandoffAsker) -> Bool { first.who == who || second.who == who }
        func isAllowed(_ asker: HandoffAsker) -> Bool { first.who == asker && wire.firstAsks || second.who == asker && wire.secondAsks }
        func other(than who: HandoffAsker) -> WireParty { first.who == who ? second : first }
    }

    /// A question on its way to one agent, and what comes of it.
    struct Entry: Sendable {
        /// Of a question in a group. `from` and `to` are the places there.
        struct Route: Sendable {
            let message: UUID, from: UUID, to: UUID
        }

        /// In a group, `wire` is the group.
        var question: AgentQuestion
        let from: WireParty, to: WireParty
        /// Of all the ones that were asked.
        let number: Int
        let end: ContinuousClock.Instant
        /// The one that it was asked in, and the only one that reads the answer.
        let asker: String
        /// The one that the other agent was in when this was asked, or the first that it was seen in after that. No question goes
        /// without it, or to another.
        var conversation: String?
        /// It is on its way, and nobody can tell yet whether it got there.
        var isLeaving = false
        /// `nil` in a wire.
        var route: Route?

        var isWaiting: Bool { if case .waiting = question.state { true } else { false } }
        var isOpen: Bool { question.state.isOpen }
        var isAnswered: Bool { if case .answered = question.state { true } else { false } }
        var bytes: Int {
            if case .answered(let text, _, _) = question.state { question.text.utf8.count + text.utf8.count } else { question.text.utf8.count }
        }
    }

    let limits: Limits
    private var lines: [Line] = []
    /// Of the wires and of the groups.
    var entries: [UUID: Entry] = [:]
    var lastNumber = 0
    private var requests: [TerminalID: [ContinuousClock.Instant]] = [:]
    var news: [News] = []

    var circles: [Circle] = []
    /// The ones that are over, from the oldest.
    var past: [Circle] = []
    /// The questions of the groups, also of those.
    var messages: [UUID: Message] = [:]
    /// The wires and the groups that no window shows.
    private(set) var hidden: Set<UUID> = []

    init(limits: Limits = Limits()) { self.limits = limits }

    /// What changed since the last time.
    func takeNews() -> [News] {
        defer { news = [] }
        return news
    }

    // MARK: Who sees it

    func isSeen(_ place: UUID) -> Bool { !hidden.contains(place) }
    /// These, and no others. In them nothing goes by, and the time goes on.
    func hide(_ places: Set<UUID>) { hidden = places }

    /// There is nothing else to wait for, and it may go to the one who asked.
    func isReady(_ question: UUID) -> Bool {
        if let message = messages[question] { return !message.isOpen && isSeen(message.question.group) }
        return entries[question].map { $0.route == nil && !$0.isOpen && isSeen($0.question.wire) } == true
    }

    // MARK: Wires

    var wires: [LiveWire] { lines.map(state) }
    /// Of all the wires, in the order they were asked.
    var questions: [AgentQuestion] { inOrder.filter { $0.route == nil }.map(\.question) }
    var inOrder: [Entry] { entries.values.sorted { $0.number < $1.number } }

    /// Waits for the person. The rest of a message that already went to someone does not: it counted, once.
    private func isPaused(_ entry: Entry) -> Bool {
        if let route = entry.route {
            return messages[route.message]?.isCounted != true && circles.contains { $0.id == entry.question.wire && $0.row >= limits.row }
        }
        return lines.contains { $0.wire.id == entry.question.wire && state($0).isPaused }
    }
    private func state(_ line: Line) -> LiveWire { LiveWire(wire: line.wire, isPaused: line.row >= limits.row) }

    /// The two are the ones of `wire`, as the service found them now.
    func connect(_ wire: Wire, _ first: WireParty, _ second: WireParty) -> WireOutcome {
        guard first.who.terminal != second.who.terminal else { return .refused(.sameTerminal, terminal: first.who.terminal) }
        guard wire.firstAsks || wire.secondAsks else { return .refused(.nothingAllowed, terminal: nil) }
        for (isAsked, party) in [(wire.firstAsks, second), (wire.secondAsks, first)] where isAsked && !party.receives {
            return .refused(.cannotReceive, terminal: party.who.terminal)
        }
        if let index = lines.firstIndex(where: { $0.wire.id == wire.id }) {
            if lines[index].first == first, lines[index].second == second {
                lines[index].wire = wire
                for id in lines[index].questions { dropIfNotAllowed(id) }
                news.append(.wire(state(lines[index])))
                return .connected(state(lines[index]))
            }
            // It was of others, and nobody looked since they left.
            end(at: index, as: .agentChanged)
        }
        let terminals: Set = [first.who.terminal, second.who.terminal]
        if let same = lines.first(where: { [$0.first.who.terminal, $0.second.who.terminal] as Set == terminals }) { return .exists(same.wire.id) }
        guard lines.count < limits.wires else { return .refused(.tooMany, terminal: nil) }
        let line = Line(wire: wire, first: first, second: second)
        lines.append(line)
        news.append(.wire(state(line)))
        return .connected(state(line))
    }

    func disconnect(_ id: UUID) -> WireCut {
        guard let index = lines.firstIndex(where: { $0.wire.id == id }) else { return WireCut() }
        let gone = lines[index].questions.filter { id in
            guard let entry = entries[id] else { return false }
            return entry.isLeaving || !entry.isWaiting && !entry.isAnswered && entry.question.deliveredAt != nil
        }
        end(at: index, as: .disconnected)
        return WireCut(alreadyGone: gone)
    }

    /// The wires of these are gone, with all that was in them.
    func end(as reason: WireEnding, where isOver: (WireParty) -> Bool) {
        for index in lines.indices.reversed() where isOver(lines[index].first) || isOver(lines[index].second) { end(at: index, as: reason) }
    }

    private func end(at index: Int, as reason: WireEnding) {
        let line = lines.remove(at: index)
        for id in line.questions { entries[id] = nil }
        news.append(.ended(line.wire.id, reason, questions: line.questions))
    }

    func forget(_ terminal: TerminalID) { requests[terminal] = nil }

    /// The person did something in this terminal, and so knows what goes on there.
    func personActed(in terminal: TerminalID) {
        for index in lines.indices where [lines[index].first, lines[index].second].contains(where: { $0.who.terminal == terminal }) {
            restart(index)
        }
        for index in circles.indices where circles[index].seats.contains(where: { $0.terminal == terminal }) { restart(circle: index) }
    }

    /// False when the wire is gone.
    func goOn(_ id: UUID) -> Bool {
        guard let index = lines.firstIndex(where: { $0.wire.id == id }) else { return false }
        restart(index)
        return true
    }

    private func restart(_ index: Int) {
        let wasPaused = state(lines[index]).isPaused
        lines[index].row = 0
        if wasPaused { tellPause(index) }
    }

    /// With `isAnswer`, one more. A question to several counts once, when it first goes.
    private func count(_ entry: Entry, isAnswer: Bool) {
        if let route = entry.route {
            if !isAnswer {
                guard messages[route.message]?.isCounted == false else { return }
                messages[route.message]?.isCounted = true
            }
            if let index = circles.firstIndex(where: { $0.id == entry.question.wire }) { countMessage(circle: index) }
            return
        }
        guard let index = lines.firstIndex(where: { $0.wire.id == entry.question.wire }) else { return }
        let wasPaused = state(lines[index]).isPaused
        lines[index].row += 1
        if state(lines[index]).isPaused != wasPaused { tellPause(index) }
    }

    private func tellPause(_ index: Int) {
        let live = state(lines[index])
        news.append(.wire(live))
        tellReason(in: live.wire.id)
    }

    /// What waits in a paused wire or group waits for the person, and after that for the agent again.
    func tellReason(in place: UUID) {
        for entry in inOrder where entry.question.wire == place && entry.isWaiting && !entry.isLeaving {
            let isPaused = isPaused(entry)
            if (entry.question.state == .waiting(.paused)) != isPaused { settle(entry.question.id, .waiting(isPaused ? .paused : .busy)) }
        }
    }

    // MARK: What the agents ask for

    /// Before anything is looked at for a request. False when there were too many.
    func admit(_ terminal: TerminalID, at now: ContinuousClock.Instant) -> Bool {
        let recent = (requests[terminal] ?? []).filter { now - $0 < limits.requestPeriod }
        requests[terminal] = recent.count < limits.requests ? recent + [now] : recent
        return recent.count < limits.requests
    }

    func others(than who: HandoffAsker) -> [Other] {
        lines.filter { $0.has(who) }.map { line in
            let other = line.other(than: who)
            return Other(id: line.wire.id, party: other, mayAsk: line.isAllowed(who), mayBeAsked: line.isAllowed(other.who))
        }
    }

    /// The questions that got to this one, in the conversation that it is in, and that it did not answer.
    func received(by who: HandoffAsker, in conversation: String?) -> [(question: AgentQuestion, from: Other)] {
        inOrder.filter {
            $0.to.who == who && !$0.isWaiting && !$0.isAnswered && $0.question.deliveredAt != nil && Self.isSame($0.conversation, conversation)
        }.compactMap { entry in
            let from = entry.route == nil ? others(than: who).first { $0.id == entry.question.wire } : asker(of: entry)
            return from.map { (entry.question, $0) }
        }
    }

    /// A question that this one asked, in the conversation that it is in.
    func asked(_ id: UUID, by who: HandoffAsker, in conversation: String?) -> (question: AgentQuestion, to: Other)? {
        guard let entry = entries[id], entry.route == nil, entry.from.who == who, Self.isSame(entry.asker, conversation),
              let other = others(than: who).first(where: { $0.id == entry.question.wire }) else { return nil }
        return (entry.question, other)
    }

    /// Codex only shows how the id of its conversation starts. One that is not known is not the same as any.
    static func isSame(_ one: String?, _ other: String?) -> Bool {
        guard let one, let other, !one.isEmpty, !other.isEmpty else { return false }
        return one.hasPrefix(other) || other.hasPrefix(one)
    }

    private func line(from who: HandoffAsker, _ wire: UUID?) throws(AgentFailure) -> Line {
        let allowed = lines.filter { $0.isAllowed(who) && (wire == nil || $0.wire.id == wire) }
        guard let line = allowed.first else { throw AgentFailure(.notConnected) }
        guard allowed.count == 1 else { throw AgentFailure(.severalConnected) }
        return line
    }

    /// Whom a question of this one would go to.
    func receiver(from who: HandoffAsker, _ wire: UUID?) throws(AgentFailure) -> WireParty { try line(from: who, wire).other(than: who) }

    /// `text` has nothing to clean anymore. Returns the question, which waits. `destination` is the conversation that the other agent is
    /// in now. `nil` when it is not in any that is known, and then the question is for the first one that it is seen in.
    ///
    /// Who asks has to be in a known one. Otherwise, whatever conversation the process went to would read the answer.
    func ask(
        _ who: HandoffAsker, in conversation: String?, to destination: String?, wire: UUID?, text: String, on date: Date,
        at now: ContinuousClock.Instant
    ) throws(AgentFailure) -> UUID {
        let line = try line(from: who, wire), other = line.other(than: who)
        guard isSeen(line.wire.id) else { throw AgentFailure(.noWindow) }
        guard let conversation, !conversation.isEmpty else { throw AgentFailure(.askerUnknown) }
        guard !text.isEmpty else { throw AgentFailure(.textEmpty) }
        guard text.utf8.count <= AgentRequest.maxText else { throw AgentFailure(.textTooLong) }
        guard !waits(other.who, for: who) else { throw AgentFailure(.wouldGoAround, agent: other.agent) }
        guard !isFull(other.who, in: line.wire.id) else { throw AgentFailure(.queueFull, agent: other.agent) }
        lastNumber += 1
        let question = AgentQuestion(
            id: UUID(), wire: line.wire.id, number: line.lastNumber + 1, from: who.terminal, text: text, askedAt: date,
            state: .waiting(state(line).isPaused ? .paused : .busy)
        )
        entries[question.id] = Entry(
            question: question, from: line.first.who == who ? line.first : line.second, to: other, number: lastNumber, end: now + limits.time,
            asker: conversation, conversation: destination
        )
        if let index = lines.firstIndex(where: { $0.wire.id == line.wire.id }) {
            lines[index].lastNumber += 1
            lines[index].questions.append(question.id)
        }
        news.append(.question(question))
        return question.id
    }

    /// Whether too many wait for this one already, for one more of this wire or group.
    func isFull(_ who: HandoffAsker, in place: UUID) -> Bool {
        entries.values.count {
            $0.to.who == who && $0.isWaiting && ($0.question.wire == place || $0.question.state != .waiting(.paused))
        } >= limits.waiting
    }

    /// Whether `one` expects an answer that only comes after `other` does something, also through the ones in between, by wires and by
    /// groups.
    func waits(_ one: HandoffAsker, for other: HandoffAsker) -> Bool {
        var seen: Set<HandoffAsker> = [], next = [one]
        while let who = next.popLast() {
            if who == other { return true }
            if seen.insert(who).inserted { next += entries.values.filter { $0.from.who == who && $0.isOpen }.map(\.to.who) }
        }
        return false
    }

    /// Also after the time, after the turn and in a pause: whatever comes from the conversation that got it is of that question, and
    /// nothing is asked again.
    func answer(
        _ id: UUID, by who: HandoffAsker, in conversation: String?, text: String, on date: Date, at now: ContinuousClock.Instant
    ) throws(AgentFailure) {
        guard let entry = entries[id], entry.to.who == who, entry.isLeaving || entry.question.deliveredAt != nil,
              Self.isSame(entry.conversation, conversation) else {
            throw AgentFailure(.questionUnknown)
        }
        guard !entry.isAnswered else { throw AgentFailure(.alreadyAnswered) }
        guard !text.isEmpty else { throw AgentFailure(.textEmpty) }
        guard text.utf8.count <= AgentRequest.maxText else { throw AgentFailure(.textTooLong) }
        if entry.question.deliveredAt == nil { entries[id]?.question.deliveredAt = date }
        entries[id]?.isLeaving = false
        settle(id, .answered(text, at: date, isLate: now >= entry.end))
        // Nobody had said yet that the question got there.
        if entry.isLeaving { count(entry, isAnswer: false) }
        count(entry, isAnswer: true)
    }

    /// Only while it waits. False when it went, or is on its way. `reason` says who did it, and without it that is the person.
    func cancel(_ id: UUID, as reason: AgentQuestion.Undelivered = .canceled) -> Bool {
        if isOfGroup(id) { return cancel(message: id, as: reason) }
        guard let entry = entries[id], entry.route == nil, entry.isWaiting, !entry.isLeaving else { return false }
        settle(id, .notDelivered(reason))
        return true
    }

    // MARK: On the way

    /// Who asked what waits for this one.
    func askers(of who: HandoffAsker) -> Set<WireParty> { Set(entries.values.filter { $0.to.who == who && $0.isWaiting }.map(\.from)) }

    /// The ones that have a question to get, or one to answer.
    var expected: Set<WireParty> { Set(entries.values.filter(\.isOpen).map(\.to)) }

    /// Whether this one has a question and may still answer it in the same turn.
    func isAnswering(_ who: HandoffAsker) -> Bool { entries.values.contains { $0.to.who == who && $0.question.state == .delivered } }

    /// What goes to this one now: one question at a time, in the order they were asked. The ones of a paused wire or
    /// group let the others by, and so do the ones that no window would show.
    func next(for who: HandoffAsker) -> (question: AgentQuestion, from: WireParty)? {
        guard !isAnswering(who), !entries.values.contains(where: { $0.to.who == who && $0.isLeaving }) else { return nil }
        return inOrder.first { $0.to.who == who && $0.isWaiting && !isPaused($0) && !hidden.contains($0.question.wire) }.map { ($0.question, $0.from) }
    }

    /// Why nothing gets to this one now. What waits for the person says that instead.
    func hold(for who: HandoffAsker, _ reason: AgentQuestion.Waiting) {
        for (id, entry) in entries where entry.to.who == who && entry.isWaiting && !entry.isLeaving && entry.question.state != .waiting(reason)
            && !isPaused(entry) {
            settle(id, .waiting(reason))
        }
    }

    /// Right before it leaves, for the conversation that is there. False when it is not to be sent anymore.
    func begin(_ id: UUID, in conversation: String) -> Bool {
        guard let entry = entries[id], entry.isWaiting, next(for: entry.to.who)?.question.id == id,
              entry.conversation == nil || Self.isSame(entry.conversation, conversation) else { return false }
        entries[id]?.conversation = conversation
        entries[id]?.isLeaving = true
        return true
    }

    /// The one that is on its way there.
    func leaving(to who: HandoffAsker) -> UUID? { entries.values.first { $0.to.who == who && $0.isLeaving }?.question.id }

    func isLeaving(_ id: UUID) -> Bool { entries[id]?.isLeaving == true }
    /// The last look, right before it leaves. False when it was cut meanwhile, or when nobody would see it.
    func mayGo(_ id: UUID) -> Bool { entries[id].map { $0.isLeaving && !hidden.contains($0.question.wire) } == true }

    func arrived(_ id: UUID, on date: Date) { finish(id, .delivered, date) }
    /// It may have got there, and nobody can tell.
    func lost(_ id: UUID, on date: Date) { finish(id, .unanswered(.notConfirmed), date) }

    /// Nothing gets to this one, also of what waits for it.
    func refused(by who: HandoffAsker) {
        for entry in inOrder where entry.to.who == who && entry.isWaiting {
            entries[entry.question.id]?.isLeaving = false
            settle(entry.question.id, .notDelivered(.refused))
        }
    }

    private func finish(_ id: UUID, _ state: AgentQuestion.State, _ date: Date?) {
        guard let entry = entries[id], entry.isLeaving else { return }
        entries[id]?.isLeaving = false
        entries[id]?.question.deliveredAt = date
        settle(id, state)
        count(entry, isAnswer: false)
    }

    /// It did not go, for sure, and waits again.
    func returned(_ id: UUID) {
        guard let entry = entries[id], entry.isLeaving else { return }
        entries[id]?.isLeaving = false
        dropIfNotAllowed(id)
        tellReason(in: entry.question.wire)
    }

    /// The conversation that this agent is in now. What waited for another one does not go to it, and what another one asked does not
    /// go anywhere: there would be nobody to read the answer.
    func isIn(_ conversation: String, _ who: HandoffAsker) {
        for entry in inOrder where entry.from.who == who && entry.isWaiting && !entry.isLeaving {
            if !Self.isSame(entry.asker, conversation) { settle(entry.question.id, .notDelivered(.conversationChanged)) }
        }
        for (id, entry) in entries where entry.to.who == who && entry.isOpen && !entry.isLeaving {
            guard let before = entry.conversation else {
                entries[id]?.conversation = conversation
                continue
            }
            guard !Self.isSame(before, conversation) else { continue }
            settle(id, entry.isWaiting ? .notDelivered(.conversationChanged) : .unanswered(.conversationChanged))
        }
    }

    /// This one is not doing anything anymore, and what it got has no answer.
    func endedTurn(_ who: HandoffAsker) {
        for (id, entry) in entries where entry.to.who == who && entry.question.state == .delivered { settle(id, .unanswered(.turnEnded)) }
    }

    /// The ones that took too long.
    func expire(at now: ContinuousClock.Instant) {
        for entry in inOrder where entry.isOpen && !entry.isLeaving && entry.end <= now {
            settle(entry.question.id, entry.isWaiting ? .notDelivered(.timedOut) : .unanswered(.timedOut))
        }
    }

    private func dropIfNotAllowed(_ id: UUID) {
        // In a group, what is not allowed anymore is cut right then.
        guard let entry = entries[id], entry.route == nil, entry.isWaiting, !entry.isLeaving,
              lines.first(where: { $0.wire.id == entry.question.wire })?.isAllowed(entry.from.who) != true else { return }
        settle(id, .notDelivered(.notAllowed))
    }

    func settle(_ id: UUID, _ state: AgentQuestion.State) {
        guard entries[id] != nil else { return }
        entries[id]?.question.state = state
        if let entry = entries[id] {
            if let route = entry.route { return settled(entry, route) }
            news.append(.question(entry.question))
            trim(entry.question.wire, except: id)
        }
    }

    /// The oldest ones that are over go first. Not the one that just changed: nobody read it yet, and it may be an old one that was
    /// answered late.
    private func trim(_ wire: UUID, except changed: UUID) {
        guard let index = lines.firstIndex(where: { $0.wire.id == wire }) else { return }
        while true {
            let all = lines[index].questions.compactMap { entries[$0] }
            guard all.count > limits.kept || all.reduce(0, { $0 + $1.bytes }) > limits.keptBytes,
                  let oldest = all.first(where: { !$0.isOpen && !$0.isLeaving && $0.question.id != changed }) else { return }
            entries[oldest.question.id] = nil
            lines[index].questions.removeAll { $0 == oldest.question.id }
        }
    }
}
