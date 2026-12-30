import Dispatch
import Foundation
import NexoProcess
import NexoProtocol

/// Which conversation an agent that is running is in. Asked away from the queue of the terminals.
typealias ConversationFinding = @Sendable (SeenAgent) async -> AgentTrail.Reading

/// Finds the conversations of the agents in the disk, and never looks at what was said in them.
///
/// Claude Code leaves in a file which one it is in. Antigravity tells the service by itself, and here is only where that one is.
/// Codex is known only when it was opened with `nexo codex`: then its own server is who has the conversation. Of any other Codex
/// nothing is known, and a request about it is refused.
struct ConversationFinder: Sendable {
    /// Of the account. A variable of the terminal could say another one.
    let home: URL
    var codex: CodexServers?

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

    /// Where these are now, in the same order. One where nothing was said has no file, and is left out. Throws when one of the
    /// `silent` may have had a conversation. Blocks its thread.
    func sources(
        of conversations: [PastConversation], silent: [SilentSession] = []
    ) throws(AgentFailure) -> [ConversationSource] {
        try check(silent)
        var sources: [ConversationSource] = []
        for conversation in conversations {
            if conversation.agent == .codex, let codex, let link = conversation.codex {
                // The server does not answer about one where nothing was said.
                guard conversation.hasStarted else { continue }
                sources.append(ConversationSource(
                    agent: .codex, id: conversation.id, content: codex.content(of: conversation.id, in: link), began: conversation.began
                ))
                continue
            }
            if let file = try file(of: conversation) {
                sources.append(ConversationSource(
                    agent: conversation.agent, id: conversation.id, content: .file(file), began: conversation.began
                ))
            } else if conversation.hasStarted {
                throw AgentFailure(.conversationUnreadable, agent: conversation.agent)
            }
        }
        return sources
    }

    /// With no conversation that changed meanwhile, these had none. The times say only that, and never which one it was.
    private func check(_ silent: [SilentSession]) throws(AgentFailure) {
        guard let first = silent.first else { return }
        let traces: [AntigravitySession.Trace]
        do throws(SessionFailure) { traces = try AntigravitySession.traces(home: home) } catch {
            throw AgentFailure(.conversationUnknown, agent: first.agent)
        }
        for session in silent {
            // One that is still there, out of sight, is not over.
            let end = session.run.isAlive ? .distantFuture : session.ended ?? .distantFuture
            guard !traces.contains(where: { $0.mayBelong(from: session.began, to: end) }) else {
                throw AgentFailure(.conversationUnknown, agent: session.agent)
            }
        }
    }

    /// `nil` when there is none.
    private func file(of conversation: PastConversation) throws(AgentFailure) -> SessionFile? {
        do throws(SessionFailure) {
            switch conversation.agent {
            case .claudeCode: return try ClaudeSession.conversation(conversation.id, in: conversation.folder, home: home)
            case .antigravity: return try AntigravitySession.conversation(conversation.id, home: home)
            case .codex: break
            }
        } catch {
            throw AgentFailure(.conversationUnreadable, agent: conversation.agent)
        }
        throw AgentFailure(.conversationUnknown, agent: conversation.agent)
    }
}
