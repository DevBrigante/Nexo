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

    private struct Entry: Sendable {
        let agent: Agent
        let run: ProcessRun
        let began: Date
        let first: ContinuousClock.Instant
        var last: ContinuousClock.Instant
        /// With `/clear` the same process goes to another one, and only the last one counts.
        var conversation: (id: String, folder: String?, hasStarted: Bool)?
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
    mutating func hear(_ reading: Reading, from seen: SeenAgent, at date: Date, _ now: ContinuousClock.Instant) {
        if !entries.contains(where: { $0.run == seen.run }) { note(seen, at: date, now) }
        know(reading, of: seen.run)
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
