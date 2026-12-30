import Dispatch
import Foundation
import NexoProcess
import NexoProtocol

/// Which conversation an agent that is running is in. Asked away from the queue of the terminals.
typealias ConversationFinding = @Sendable (SeenAgent) async -> AgentTrail.Reading

/// Finds the conversations of the agents in the disk, and never looks at what was said in them.
///
/// Claude Code tells which one it is in, and Codex only when it was opened with `nexo codex`: then its own server is who has the
/// conversation. Of the others nothing is known, and a request about them is refused.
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

    /// Where these are now, in the same order. One where nothing was said has no file, and is left out. Blocks its thread.
    func sources(of conversations: [PastConversation]) throws(AgentFailure) -> [ConversationSource] {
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
            guard conversation.agent == .claudeCode else { throw AgentFailure(.conversationUnknown, agent: conversation.agent) }
            let file: URL?
            do throws(ClaudeSession.Failure) {
                file = try ClaudeSession.conversation(conversation.id, in: conversation.folder, home: home)
            } catch {
                throw AgentFailure(.conversationUnreadable, agent: conversation.agent)
            }
            if let file {
                sources.append(ConversationSource(
                    agent: conversation.agent, id: conversation.id, content: .file(file), began: conversation.began
                ))
            } else if conversation.hasStarted {
                throw AgentFailure(.conversationUnreadable, agent: conversation.agent)
            }
        }
        return sources
    }
}
