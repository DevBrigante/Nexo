import Foundation
import NexoProcess
import NexoProtocol

/// Who asks for what was said in a terminal: one process of one agent, in one opening of the terminal.
struct HandoffAsker: Hashable, Sendable {
    let terminal: TerminalID
    /// Tells apart two terminals that had the same id, one after the other.
    let order: Int
    let run: ProcessRun
}

/// The packages in memory and the questions about them. It only decides: who waits, and how, is up to `ServiceCore`.
///
/// Each terminal has at most one package. It is made for one process of an agent, the person says yes or no to it, and with a yes
/// that process gets it as many times as it asks. It is gone with that process, with a no and with the time.
final class HandoffDesk {
    struct Limits: Sendable {
        /// For each terminal, so that an agent that does not stop leaves the others alone.
        var requests = 30
        var requestPeriod = Duration.seconds(60)
        /// Of an agent that says which conversation it is in, at the end of each turn. Apart from the requests.
        var notices = 120
        var noticePeriod = Duration.seconds(60)
        /// The person gets no more than these from one terminal, whoever asks.
        var questions = 5
        var questionPeriod = Duration.seconds(10 * 60)
        /// After a no, the same process does not get to ask the person again before this, and after so many it never does.
        var pauseAfterNo = Duration.seconds(2 * 60)
        var noes = 3
        /// The person hears of a refusal once, and of the same one only after this, also when the agent was opened again.
        var refusalPeriod = Duration.seconds(10 * 60)
        /// Of a package, since it was made, allowed or used.
        var package = Duration.seconds(10 * 60)
    }

    enum Start: Equatable, Sendable {
        /// The person already said yes to this process, and nothing else is asked.
        case allowed
        /// The question of before is still open, and now `waiter` waits for it.
        case joined
        /// There is nothing yet. `waiter` has the place, and brings the package or lets go of it.
        case prepare
        case refused(AgentRefusal)
    }

    /// What became of a question, for the windows and for who waits.
    struct Settled: Equatable, Sendable {
        let id: UUID
        let waiter: UUID?
    }

    private struct Entry {
        enum Step {
            case preparing(UUID)
            /// Without anyone waiting, a yes is still good for the next request.
            case asking(HandoffQuestion, HandoffPackage, waiter: UUID?)
            case allowed(HandoffPackage)
        }

        let asker: HandoffAsker
        var step: Step
        var end: ContinuousClock.Instant

        var settled: Settled? { if case .asking(let question, _, let waiter) = step { Settled(id: question.id, waiter: waiter) } else { nil } }
    }

    let limits: Limits
    private var entries: [TerminalID: Entry] = [:]
    private var noes: [HandoffAsker: (count: Int, last: ContinuousClock.Instant)] = [:]
    private var told: [TerminalID: [HandoffRefusal: ContinuousClock.Instant]] = [:]
    private var requests: [TerminalID: [ContinuousClock.Instant]] = [:]
    private var notices: [TerminalID: [ContinuousClock.Instant]] = [:]
    private var asked: [TerminalID: [ContinuousClock.Instant]] = [:]
    /// In the order they were asked.
    private(set) var questions: [HandoffQuestion] = []

    init(limits: Limits = Limits()) { self.limits = limits }

    /// Before anything is read for a request. False when there were too many.
    func admit(_ terminal: TerminalID, at now: ContinuousClock.Instant) -> Bool {
        let recent = Self.recent(requests[terminal], limits.requestPeriod, now)
        requests[terminal] = recent.count < limits.requests ? recent + [now] : recent
        return recent.count < limits.requests
    }

    /// The same, for what an agent says of itself.
    func admitNotice(_ terminal: TerminalID, at now: ContinuousClock.Instant) -> Bool {
        let recent = Self.recent(notices[terminal], limits.noticePeriod, now)
        notices[terminal] = recent.count < limits.notices ? recent + [now] : recent
        return recent.count < limits.notices
    }

    /// What this process may have now. Each use keeps it for longer.
    func package(for asker: HandoffAsker, at now: ContinuousClock.Instant) -> HandoffPackage? {
        guard let entry = entries[asker.terminal], entry.asker == asker, now < entry.end, case .allowed(let package) = entry.step
        else { return nil }
        entries[asker.terminal]?.end = now + limits.package
        return package
    }

    /// `settled` is a question of another process of this terminal, which gives way to this one.
    func start(_ asker: HandoffAsker, hasWindow: Bool, waiter: UUID, at now: ContinuousClock.Instant) -> (start: Start, settled: Settled?) {
        let entry = entries[asker.terminal].flatMap { now < $0.end ? $0 : nil }
        if let entry, entry.asker == asker, case .allowed = entry.step { return (.allowed, nil) }
        guard hasWindow else { return (.refused(.noWindow), nil) }
        if let no = noes[asker], no.count >= limits.noes || now - no.last < limits.pauseAfterNo { return (.refused(.denied), nil) }
        switch entry?.step {
        case .preparing, .asking(_, _, waiter: .some): return (.refused(.alreadyAsking), nil)
        case .asking(let question, let package, waiter: nil) where entry?.asker == asker:
            entries[asker.terminal]?.step = .asking(question, package, waiter: waiter)
            return (.joined, nil)
        case .asking, .allowed, nil: break
        }
        guard Self.recent(asked[asker.terminal], limits.questionPeriod, now).count < limits.questions else {
            return (.refused(.tooMany), nil)
        }
        let settled = remove(asker.terminal)
        entries[asker.terminal] = Entry(asker: asker, step: .preparing(waiter), end: now + limits.package)
        return (.prepare, settled)
    }

    /// `nil` when `waiter` lost its place meanwhile.
    func ask(
        _ waiter: UUID, about package: HandoffPackage, from agents: [Agent], to agent: Agent, at now: ContinuousClock.Instant
    ) -> HandoffQuestion? {
        guard let (terminal, entry) = entries.first(where: { if case .preparing(waiter) = $0.value.step { true } else { false } }),
              now < entry.end else { return nil }
        let question = HandoffQuestion(
            id: UUID(), terminal: terminal, from: Self.once(agents), to: agent, head: package.head,
            leftOutBeginning: package.leftOutBeginning, mayMiss: package.mayMiss
        )
        asked[terminal] = Self.recent(asked[terminal], limits.questionPeriod, now) + [now]
        entries[terminal]?.step = .asking(question, package, waiter: waiter)
        entries[terminal]?.end = now + limits.package
        questions.append(question)
        return question
    }

    /// It got tired of waiting, or left. The question stays, and a place without one does not.
    func leave(_ waiter: UUID) {
        for (terminal, entry) in entries {
            switch entry.step {
            case .preparing(waiter): entries[terminal] = nil
            case .asking(let question, let package, waiter: waiter):
                entries[terminal]?.step = .asking(question, package, waiter: nil)
            default: break
            }
        }
    }

    /// `nil` when nobody asks that anymore.
    func answer(_ id: UUID, allow: Bool, at now: ContinuousClock.Instant) -> Settled? {
        guard let (terminal, entry) = entries.first(where: { $0.value.settled?.id == id }), now < entry.end,
              case .asking(_, let package, _) = entry.step, let settled = entry.settled else { return nil }
        questions.removeAll { $0.id == id }
        if allow {
            entries[terminal]?.step = .allowed(package)
            entries[terminal]?.end = now + limits.package
        } else {
            entries[terminal] = nil
            noes[entry.asker] = ((noes[entry.asker]?.count ?? 0) + 1, now)
        }
        return settled
    }

    /// What the person has to hear of this failure, if anything. An agent that insists does not repeat it. `earlier` are the ones
    /// whose work was asked for, as far as they are known.
    func refusal(
        _ failure: AgentFailure, of asker: HandoffAsker, from earlier: [Agent], to agent: Agent, at now: ContinuousClock.Instant
    ) -> HandoffRefusal? {
        let reason: HandoffRefusal.Reason, from: [Agent]
        switch failure.reason {
        case .conversationUnknown: (reason, from) = (.unknown, [failure.agent].compactMap(\.self))
        case .conversationToResume: (reason, from) = (.toResume, [failure.agent].compactMap(\.self))
        case .conversationUnreadable: (reason, from) = (.unreadable, [failure.agent].compactMap(\.self))
        case .conversationShared: (reason, from) = (.shared, [failure.agent].compactMap(\.self))
        case .filesUnreadable, .notGathered: (reason, from) = (.notGathered, Self.once(earlier))
        default: return nil
        }
        let refusal = HandoffRefusal(terminal: asker.terminal, from: from, to: agent, reason: reason)
        if let last = told[asker.terminal]?[refusal], now - last < limits.refusalPeriod { return nil }
        told[asker.terminal, default: [:]][refusal] = now
        return refusal
    }

    /// Whatever these had is gone.
    func end(where isOver: (HandoffAsker) -> Bool) -> [Settled] {
        for asker in noes.keys where isOver(asker) { noes[asker] = nil }
        return entries.filter { isOver($0.value.asker) }.keys.compactMap(remove)
    }

    /// Nobody is left to answer. What was already allowed still counts.
    func endQuestions() -> [Settled] { entries.filter { $0.value.settled != nil }.keys.compactMap(remove) }

    /// Forgets what is too old.
    func expire(at now: ContinuousClock.Instant) -> [Settled] { entries.filter { $0.value.end <= now }.keys.compactMap(remove) }

    /// When something here is too old next.
    var nextEnd: ContinuousClock.Instant? { entries.values.map(\.end).min() }

    /// What was refused here is said once more.
    func tellAgain(_ terminal: TerminalID) { told[terminal] = nil }

    func forget(_ terminal: TerminalID) {
        requests[terminal] = nil
        notices[terminal] = nil
        asked[terminal] = nil
        told[terminal] = nil
    }

    private func remove(_ terminal: TerminalID) -> Settled? {
        guard let settled = entries.removeValue(forKey: terminal)?.settled else { return nil }
        questions.removeAll { $0.id == settled.id }
        return settled
    }

    private static func once(_ agents: [Agent]) -> [Agent] {
        agents.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    private static func recent(_ list: [ContinuousClock.Instant]?, _ period: Duration, _ now: ContinuousClock.Instant) -> [ContinuousClock.Instant] {
        (list ?? []).filter { now - $0 < period }
    }
}
