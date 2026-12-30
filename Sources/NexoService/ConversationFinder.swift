import Dispatch
import Foundation
import NexoProcess
import NexoProtocol

/// Which conversation an agent that is running is in. Asked away from the queue of the terminals.
typealias ConversationFinding = @Sendable (SeenAgent) async -> AgentTrail.Reading
/// What there is in the disk right after an agent left. `nil` when it could not be seen.
typealias LeftAgentLooking = @Sendable (LeftAgent) async -> AgentTrail.Ending?

/// Finds the conversations of the agents in the disk, and never looks at what was said in them.
///
/// Claude Code leaves in a file which one it is in. Antigravity tells the service by itself, and here is only where that one is.
/// Codex is known only when it was opened with `nexo codex`: then its own server is who has the conversation. Of any other Codex
/// nothing is known until a later one of those tells of it: see `UnfollowedCodex`.
struct ConversationFinder: Sendable {
    /// Of the account. A variable of the terminal could say another one.
    let home: URL
    var codex: CodexServers?
    /// Of this app, in Antigravity.
    var plugin = AppChannel.current.pluginName

    static func ofAccount(codex: CodexServers? = nil) -> ConversationFinder {
        ConversationFinder(
            home: URL(filePath: UserShell.fromAccount().environment["HOME"] ?? NSHomeDirectory(), directoryHint: .isDirectory), codex: codex
        )
    }

    func current() -> ConversationFinding {
        let readings = FreshReadings<ProcessRun, AgentTrail.Reading>(
            queue: DispatchQueue(label: "nexo.conversation", attributes: .concurrent)
        )
        return { seen in
            await readings.read(seen.run, within: .seconds(1)) { conversation(of: seen, in: ProcessRecord.folder(of: seen.run.pid)) }
                ?? .nothing
        }
    }

    func leftAgents() -> LeftAgentLooking {
        struct Key: Hashable { let run: ProcessRun, id: String? }
        let readings = FreshReadings<Key, AgentTrail.Ending?>(queue: DispatchQueue(label: "nexo.left-agent", attributes: .concurrent))
        let limit = Duration.seconds(2)
        return { left in
            await readings.read(Key(run: left.run, id: left.conversation?.id), within: limit) {
                let end = GitCommand.Deadline(awakeFor: limit)
                return ending(of: left) { end.remaining() <= 0 }
            } ?? nil
        }
    }

    /// Only of what was there when it left: with something that came after that, it is `nil`.
    func ending(of left: LeftAgent, isOver: () -> Bool = { false }) -> AgentTrail.Ending? {
        guard let conversation = left.conversation else {
            return (try? AntigravitySession.traces(home: home, isOver: isOver)).map { traces in
                .silent(traces.filter { $0.mayBelong(from: left.began, to: left.gone) })
            }
        }
        do {
            guard let mark = try file(of: conversation, isOver: isOver)?.mark() else { return .file(nil) }
            return mark.changed <= left.gone ? .file(mark) : nil
        } catch {
            return nil
        }
    }

    /// `folder` is the one of the process, as the system tells.
    func conversation(of seen: SeenAgent, in folder: String?) -> AgentTrail.Reading {
        guard seen.agent == .claudeCode, let folder else { return .nothing }
        do throws(ClaudeSession.Failure) {
            let found = try ClaudeSession.find(seen.run, in: folder, home: home)
            return .found(id: found.id, folder: folder, hasStarted: found.conversation != nil)
        } catch {
            return switch error {
            case .missing, .unreadable: .nothing
            case .unknownFormat, .otherProcess, .otherFolder, .ambiguous: .doubtful
            }
        }
    }

    /// Where these are now, in the same order, and up to where each one goes. One where nothing was said has no file, and is left
    /// out. Throws when one of the `silent` may have had a conversation that is not one of these. Blocks its thread until the end, or
    /// until `isOver`.
    func sources(
        of conversations: [PastConversation], silent: [SilentSession] = [], isOver: () -> Bool = { false }
    ) throws(AgentFailure) -> [ConversationSource] {
        do throws(AgentFailure) {
            // Before the ends of the files: whatever comes in between is then in them.
            let doubts = try doubts(about: silent, isOver)
            var sources: [ConversationSource] = []
            for conversation in conversations {
                if conversation.agent == .codex, let codex, let link = conversation.codex {
                    // The server does not answer about one where nothing was said.
                    guard conversation.hasStarted else { continue }
                    var end: Date?
                    if case .before(let date) = conversation.end { end = date }
                    let content = codex.content(of: conversation.id, in: link, until: end)
                    sources.append(ConversationSource(agent: .codex, id: conversation.id, content: content, began: conversation.began))
                    continue
                }
                guard let file = try part(of: conversation, isOver) else { continue }
                sources.append(ConversationSource(
                    agent: conversation.agent, id: conversation.id, content: .file(file), began: conversation.began,
                    // The file of Claude Code may only have what it does by itself.
                    hasSpeech: conversation.hasStarted && conversation.agent == .antigravity
                ))
            }
            try settle(doubts, with: &sources)
            return sources
        } catch {
            throw isOver() ? AgentFailure(.notGathered) : error
        }
    }

    private func part(of conversation: PastConversation, _ isOver: () -> Bool) throws(AgentFailure) -> SessionFile? {
        let unreadable = AgentFailure(.conversationUnreadable, agent: conversation.agent)
        var end: SessionMark?
        if case .at(let mark) = conversation.end {
            // What may be there by now is of someone else.
            guard let mark else {
                guard !conversation.hasStarted else { throw unreadable }
                return nil
            }
            end = mark
        }
        guard let file = try file(of: conversation, isOver: isOver) else {
            guard !conversation.hasStarted, end == nil else { throw unreadable }
            return nil
        }
        if end == nil {
            do throws(SessionFailure) { end = try file.mark() } catch { throw unreadable }
        }
        guard let end, end.size > 0 || !conversation.hasStarted else { throw unreadable }
        return file.upTo(end)
    }

    private typealias Doubt = (session: SilentSession, traces: [AntigravitySession.Trace])

    /// With no conversation that changed meanwhile, these had none. The times say only that, and never which one it was.
    private func doubts(about silent: [SilentSession], _ isOver: () -> Bool) throws(AgentFailure) -> [Doubt] {
        var all: [AntigravitySession.Trace]?, doubts: [Doubt] = []
        for session in silent {
            let unknown = AgentFailure(.conversationUnknown, agent: session.agent)
            if session.traces == nil, all == nil {
                do throws(SessionFailure) { all = try AntigravitySession.traces(home: home, isOver: isOver) } catch { throw unknown }
            }
            // One that is still there, out of sight, is not over.
            let end = session.run.isAlive ? .distantFuture : session.ended ?? .distantFuture
            let traces = session.traces ?? all?.filter { $0.mayBelong(from: session.began, to: end) } ?? []
            doubts.append((session, traces.filter { trace in !session.claims.contains { $0.explains(trace) } }))
        }
        return doubts
    }

    /// Whichever of those conversations was its own, nothing is missing when all of them go, with all that they had by then.
    private func settle(_ doubts: [Doubt], with sources: inout [ConversationSource]) throws(AgentFailure) {
        var missing: Set<String> = [], canGoBack = true
        for (session, traces) in doubts {
            for trace in traces {
                if let i = sources.firstIndex(where: { $0.has(trace) }) {
                    // The work in it may have begun there.
                    sources[i].began = min(sources[i].began, session.seen)
                } else {
                    missing.insert(trace.id)
                    canGoBack = canGoBack && session.canGoBack
                }
            }
        }
        guard !missing.isEmpty else { return }
        // Of two, going back to one would not be enough. Without the hook, neither would going back.
        let isEnough = canGoBack && missing.count == 1 && AntigravitySession.hasHook(of: plugin, home: home)
        throw AgentFailure(isEnough ? .conversationToResume : .conversationUnknown, agent: .antigravity)
    }

    /// `nil` when there is none.
    private func file(of conversation: PastConversation, isOver: () -> Bool) throws(AgentFailure) -> SessionFile? {
        do throws(SessionFailure) {
            switch conversation.agent {
            case .claudeCode: return try ClaudeSession.conversation(
                conversation.id, in: conversation.folder, home: home, isOver: isOver
            )
            case .antigravity: return try AntigravitySession.conversation(conversation.id, home: home)
            case .codex: break
            }
        } catch {
            throw AgentFailure(.conversationUnreadable, agent: conversation.agent)
        }
        throw AgentFailure(.conversationUnknown, agent: conversation.agent)
    }
}

private extension ConversationSource {
    func has(_ trace: AntigravitySession.Trace) -> Bool {
        guard agent == .antigravity, id == trace.id, case .file(let file) = content, let end = file.end else { return false }
        return end.changed >= trace.changed
    }
}
