import Foundation
import NexoProcess
import NexoProtocol

/// A conversation of an earlier agent of the terminal. Only which one it is: nothing that was said in it is kept.
struct PastConversation: Equatable, Sendable {
    let agent: Agent
    let id: String
    /// Where the agent was.
    let folder: String?
    /// Something was said in it, and there has to be a file.
    var hasStarted: Bool
    var began: Date
    /// Of Codex: how it was opened, which is how to read it.
    var codex: CodexLink?
}

/// An Antigravity that was here for a while and never said a conversation. It had none, or its hook did not run: only the disk can
/// tell.
struct SilentSession: Equatable, Sendable {
    let agent: Agent
    let run: ProcessRun
    let began: Date
    /// The first look that did not find it in front. `nil` while nobody looked.
    let ended: Date?
}

/// The agents that were in the foreground of one terminal, in order, and the conversation of each one. Only in memory, for as
/// long as the terminal is open.
struct AgentTrail: Sendable {
    /// What was found out about the conversation of an agent that is running.
    enum Reading: Equatable, Sendable {
        /// Without a `folder` when the agent does not say where it is, and its conversations are not kept by folder.
        case found(id: String, folder: String?, hasStarted: Bool)
        /// Not there yet, not there anymore, or half written: it says nothing against what is already known.
        case nothing
        /// It is there, and does not hold.
        case doubtful
    }

    static let limit = 32
    /// Whoever leaves before this and never had a conversation only ran a command, as `claude --version`.
    static let shortest = Duration.seconds(5)
    /// Whoever is there for this long was opened to be used.
    static let settling = Duration.seconds(2)

    private struct Entry: Sendable {
        let agent: Agent
        let run: ProcessRun
        let began: Date
        let first: ContinuousClock.Instant
        var last: ContinuousClock.Instant
        /// Since when it is not in front, by the first look that did not find it there.
        var ended: Date?
        /// With `/clear` the same process goes to another one, and only the last one counts.
        var conversation: (id: String, folder: String?, hasStarted: Bool)?
        /// When the hook that said this conversation started.
        var said: Date?
        var isDoubtful = false
        /// It asked for something here, and only does it in a conversation.
        var isTalking = false
    }

    private var entries: [Entry] = []
    /// The first ones made room for others.
    private(set) var hasLostOldest = false

    mutating func note(_ seen: SeenAgent, at date: Date, _ now: ContinuousClock.Instant) {
        if entries.last?.run == seen.run {
            entries[entries.count - 1].last = now
            entries[entries.count - 1].ended = nil
            return
        }
        if let i = entries.firstIndex(where: { $0.run == seen.run }) {
            // It was suspended, and is back.
            var entry = entries.remove(at: i)
            entry.last = now
            entry.ended = nil
            entries.append(entry)
            return
        }
        entries.append(Entry(agent: seen.agent, run: seen.run, began: date, first: now, last: now))
        if entries.count > Self.limit {
            entries.removeFirst()
            hasLostOldest = true
        }
    }

    /// Who is in front now, if anyone.
    mutating func see(_ inFront: ProcessRun?, at date: Date) {
        for i in entries.indices where entries[i].run != inFront && entries[i].ended == nil { entries[i].ended = date }
    }

    mutating func heard(from run: ProcessRun) {
        if let i = entries.firstIndex(where: { $0.run == run }) { entries[i].isTalking = true }
    }

    /// The conversation that is known is not the one there anymore, and nobody knows yet which one is.
    mutating func leftConversation(of run: ProcessRun, unless id: (String) -> Bool) {
        guard let i = entries.firstIndex(where: { $0.run == run }), let known = entries[i].conversation, !id(known.id) else { return }
        entries[i].isDoubtful = true
    }

    /// Whose work this one could go on with: the last other agent that did some here. `nil` for one that has just come, which may
    /// be only a command. An Antigravity that said no conversation did none that could be sent, however long it was here.
    func work(before run: ProcessRun) -> Agent? {
        guard let i = entries.firstIndex(where: { $0.run == run }), entries[i].last - entries[i].first >= Self.settling else { return nil }
        let agent = entries[i].agent
        return entries[..<i].last {
            $0.agent != agent && ($0.conversation?.hasStarted ?? ($0.agent != .antigravity && $0.last - $0.first >= Self.shortest))
        }?.agent
    }

    mutating func know(_ reading: Reading, of run: ProcessRun) {
        guard let i = entries.firstIndex(where: { $0.run == run }) else { return }
        switch reading {
        case .found(let id, let folder, let hasStarted):
            // The file may leave the disk later, and then something is missing.
            let hadStarted = entries[i].conversation.map { $0.id == id && $0.hasStarted } ?? false
            entries[i].conversation = (id, folder, hasStarted || hadStarted)
            entries[i].isDoubtful = false
        case .nothing: break
        case .doubtful: entries[i].isDoubtful = true
        }
    }

    /// The agent says by itself which one it is in, and that may come before anyone saw it in front. It does not change who was
    /// there last: one that is in the background speaks too.
    ///
    /// What counts is when each `hook` started, and not when it got here: one with more to read comes after a later one.
    mutating func hear(
        _ id: String, hasStarted: Bool, by hook: ProcessRun, from seen: SeenAgent, at date: Date, _ now: ContinuousClock.Instant
    ) {
        if !entries.contains(where: { $0.run == seen.run }) { note(seen, at: date, now) }
        guard let i = entries.firstIndex(where: { $0.run == seen.run }) else { return }
        let isSame = entries[i].conversation?.id == id
        // One that started after this very moment is of before the clock went back, and says nothing of the order.
        if let last = entries[i].said, last <= date {
            if hook.start < last {
                if isSame, hasStarted { entries[i].conversation?.hasStarted = true }
                return
            }
            if hook.start == last, !isSame || entries[i].isDoubtful {
                entries[i].isDoubtful = true
                return
            }
        }
        entries[i].said = hook.start
        know(.found(id: id, folder: nil, hasStarted: hasStarted), of: seen.run)
    }

    /// The agent said this one, and nobody listened. It may have been the last.
    mutating func miss(_ id: String, from run: ProcessRun) {
        guard let i = entries.firstIndex(where: { $0.run == run }), entries[i].conversation?.id != id else { return }
        entries[i].isDoubtful = true
    }

    /// From the oldest to the newest, each conversation once, where it was last used. Without the one of who asks, whose
    /// processes are `chain`, also when it was already open before in this terminal. Throws when it cannot tell all of them:
    /// what is left out in silence would pass for nothing. The ones of `silent` and of `unfollowed` are not here.
    func conversations(before chain: [ProcessRun], shortest: Duration = shortest) throws(AgentFailure) -> [PastConversation] {
        let asking = entries.last { chain.contains($0.run) }
        var found: [PastConversation] = []
        for entry in entries.reversed() where !chain.contains(entry.run) {
            guard let conversation = entry.conversation, !entry.isDoubtful else {
                if Self.isQuiet(entry), entry.agent == .antigravity || entry.last - entry.first < shortest { continue }
                if unfollowed(entry) != nil { continue }
                throw AgentFailure(.conversationUnknown, agent: entry.agent)
            }
            if let asking, asking.agent == entry.agent, asking.conversation?.id == conversation.id { continue }
            if let i = found.firstIndex(where: { $0.agent == entry.agent && $0.id == conversation.id }) {
                // The work in it began with the first of them.
                let newest = found[i]
                found[i] = PastConversation(
                    agent: newest.agent, id: newest.id, folder: newest.folder,
                    hasStarted: newest.hasStarted || conversation.hasStarted, began: entry.began
                )
                continue
            }
            found.append(PastConversation(
                agent: entry.agent, id: conversation.id, folder: conversation.folder, hasStarted: conversation.hasStarted,
                began: entry.began
            ))
        }
        return found.reversed()
    }

    /// The ones that nobody can tell apart from an Antigravity whose hook did not run.
    func silent(before chain: [ProcessRun], shortest: Duration = shortest) -> [SilentSession] {
        entries.filter {
            !chain.contains($0.run) && $0.agent == .antigravity && Self.isQuiet($0) && $0.last - $0.first >= shortest
        }.map {
            SilentSession(agent: $0.agent, run: $0.run, began: min($0.began, $0.run.start), ended: $0.ended)
        }
    }

    /// The ones that only a Codex that was linked after them can tell of.
    func unfollowed(before chain: [ProcessRun], shortest: Duration = shortest) -> [UnfollowedCodex] {
        entries.filter { entry in
            !chain.contains(entry.run) && (entry.conversation == nil || entry.isDoubtful)
                && !(Self.isQuiet(entry) && entry.last - entry.first < shortest)
        }.compactMap(unfollowed)
    }

    /// `nil` when there is none after it, or when the clock was set meanwhile: the time would be of something else.
    private func unfollowed(_ entry: Entry) -> UnfollowedCodex? {
        guard entry.agent == .codex, let i = entries.firstIndex(where: { $0.run == entry.run }), i + 1 < entries.count else { return nil }
        let next = entries[i + 1]
        guard abs(next.began.timeIntervalSince(entry.began) - (next.first - entry.first) / .seconds(1)) < 2 else { return nil }
        var later: [PastConversation] = []
        for one in entries[(i + 1)...].reversed() where one.agent == .codex && !one.isDoubtful {
            guard let known = one.conversation, !later.contains(where: { $0.id == known.id }) else { continue }
            later.append(PastConversation(agent: .codex, id: known.id, folder: known.folder, hasStarted: known.hasStarted, began: one.began))
        }
        guard !later.isEmpty else { return nil }
        return UnfollowedCodex(
            began: min(entry.began, entry.run.start), ended: min(entry.ended ?? next.began, next.began), mayHaveHidden: !Self.isQuiet(entry),
            later: later
        )
    }

    /// While each Codex was here, and its conversation, when that is known.
    func codexes(until now: Date) -> [(run: ProcessRun, conversation: String?, time: ClosedRange<Date>)] {
        entries.filter { $0.agent == .codex }.map { entry in
            let began = min(entry.began, entry.run.start)
            return (entry.run, entry.isDoubtful ? nil : entry.conversation?.id, began...max(began, entry.ended ?? now))
        }
    }

    private static func isQuiet(_ entry: Entry) -> Bool { entry.conversation == nil && !entry.isDoubtful && !entry.isTalking }
}
