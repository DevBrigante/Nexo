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
    let hasStarted: Bool
    let began: Date
    /// Of Codex: how it was opened, which is how to read it.
    var codex: CodexLink?
}

/// The agents that were in the foreground of one terminal, in order, and the conversation of each one. Only in memory, for as
/// long as the terminal is open.
struct AgentTrail: Sendable {
    /// What was found out about the conversation of an agent that is running.
    enum Reading: Equatable, Sendable {
        case found(id: String, folder: String, hasStarted: Bool)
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
        /// With `/clear` the same process goes to another one, and only the last one counts.
        var conversation: (id: String, folder: String, hasStarted: Bool)?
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
            return
        }
        if let i = entries.firstIndex(where: { $0.run == seen.run }) {
            // It was suspended, and is back.
            var entry = entries.remove(at: i)
            entry.last = now
            entries.append(entry)
            return
        }
        entries.append(Entry(agent: seen.agent, run: seen.run, began: date, first: now, last: now))
        if entries.count > Self.limit {
            entries.removeFirst()
            hasLostOldest = true
        }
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
    /// be only a command.
    func work(before run: ProcessRun) -> Agent? {
        guard let i = entries.firstIndex(where: { $0.run == run }), entries[i].last - entries[i].first >= Self.settling else { return nil }
        let agent = entries[i].agent
        return entries[..<i].last { $0.agent != agent && ($0.conversation?.hasStarted ?? ($0.last - $0.first >= Self.shortest)) }?.agent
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

    /// From the oldest to the newest, each conversation once, where it was last used. Without the one of who asks, whose
    /// processes are `chain`, also when it was already open before in this terminal. Throws when it cannot tell all of them:
    /// what is left out in silence would pass for nothing.
    func conversations(before chain: [ProcessRun]) throws(AgentFailure) -> [PastConversation] {
        let asking = entries.last { chain.contains($0.run) }
        var found: [PastConversation] = []
        for entry in entries.reversed() where !chain.contains(entry.run) {
            guard let conversation = entry.conversation, !entry.isDoubtful else {
                if entry.conversation == nil, !entry.isDoubtful, !entry.isTalking, entry.last - entry.first < Self.shortest { continue }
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
}
