import Dispatch
import Foundation
import NexoProcess
import NexoProtocol

/// Which conversation an agent that is running is in. Asked away from the queue of the terminals.
typealias ConversationFinding = @Sendable (SeenAgent) async -> AgentTrail.Reading
/// What a Claude Code is doing. `nil` when it cannot be told.
typealias ClaudeWatching = @Sendable (ProcessRun) async -> ClaudeSession.Moment?
/// What there is in the disk right after an agent left. `nil` when it could not be seen.
typealias LeftAgentLooking = @Sendable (LeftAgent) async -> AgentTrail.Ending?

/// What there is to send.
struct FoundConversations: Sendable {
    var sources: [ConversationSource]
    /// An Antigravity may have had one that is not there: this is the answer when nothing else goes.
    var missing: AgentFailure?
}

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

    func claudeMoments() -> ClaudeWatching {
        let readings = FreshReadings<ProcessRun, ClaudeSession.Moment?>(queue: DispatchQueue(label: "nexo.claude-moment", attributes: .concurrent))
        return { run in
            await readings.read(run, within: .seconds(1)) { [home] in
                ProcessRecord.folder(of: run.pid).flatMap { try? ClaudeSession.moment(of: run, in: $0, home: home) }
            } ?? nil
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

    /// Where these are now, and whether an Antigravity that did not say its conversation may have had one that is not one of these.
    /// Blocks its thread until the end, or until `isOver`.
    func find(
        _ conversations: [PastConversation], silent: [SilentSession], isOver: () -> Bool = { false }
    ) throws(AgentFailure) -> FoundConversations {
        // Before the ends of the files: whatever comes in between is then in them.
        let all = silent.contains { $0.traces == nil } ? try? AntigravitySession.traces(home: home, isOver: isOver) : []
        guard all != nil || !isOver() else { throw AgentFailure(.notGathered) }
        var found = FoundConversations(sources: try sources(of: conversations, isOver: isOver)), isMissing = false
        for session in silent {
            // One that is still there, out of sight, is not over.
            let end = session.run.isAlive ? .distantFuture : session.ended ?? .distantFuture
            guard let traces = session.traces ?? all?.filter({ $0.mayBelong(from: session.began, to: end) }) else {
                isMissing = true
                continue
            }
            for trace in traces {
                if let i = found.sources.firstIndex(where: { $0.has(trace) }) {
                    // The work in it may have begun there.
                    found.sources[i].began = min(found.sources[i].began, session.seen)
                } else {
                    isMissing = true
                }
            }
            if let id = session.doubtful, !found.sources.contains(where: { $0.agent == .antigravity && $0.id == id }) { isMissing = true }
        }
        if isMissing {
            // Without the hook, going back would tell nothing.
            let canGoBack = AntigravitySession.hasHook(of: plugin, home: home)
            found.missing = AgentFailure(canGoBack ? .conversationToResume : .conversationUnknown, agent: .antigravity)
        }
        return found
    }

    /// In the same order, and up to where each one goes. One where nothing was said has no file, and is left out. Only the
    /// server says that of one of Codex, when it is read: something may have been said after the last look at it.
    func sources(
        of conversations: [PastConversation], isOver: () -> Bool = { false }
    ) throws(AgentFailure) -> [ConversationSource] {
        do throws(AgentFailure) {
            var sources: [ConversationSource] = []
            for conversation in conversations {
                if conversation.agent == .codex, let codex, let link = conversation.codex {
                    var end: Date?
                    if case .before(let date) = conversation.end { end = date }
                    let content = codex.content(of: conversation.id, in: link, until: end, hasStarted: conversation.hasStarted)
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

    /// `nil` when there is none.
    private func file(of conversation: PastConversation, isOver: () -> Bool) throws(AgentFailure) -> SessionFile? {
        do throws(SessionFailure) {
            switch conversation.agent {
            case .claudeCode: return try ClaudeSession.conversation(
                conversation.id, in: conversation.folder, home: home, isOver: isOver
            )
            case .antigravity: return try AntigravitySession.conversation(conversation.id, home: home)
            case .codex, .openCode: break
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
