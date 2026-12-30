import Foundation
import NexoHandoff
import NexoProtocol
import Synchronization

/// Hands the conversations that were found to `NexoHandoff`, and what it wrote to the door.
struct ConversationWriter: HandoffWriting {
    func prepare(
        sources: [ConversationSource], head: HandoffHead?, files: [HandoffFile], other: OtherCodex?,
        until deadline: GitCommand.Deadline, stop: GitCommand.Stop
    ) throws(AgentFailure) -> HandoffPackage {
        // `NexoHandoff` only says that a conversation could not be read.
        let isLate = Late()
        var told: [HandoffSource] = []
        for source in sources {
            let kind = try Self.kind(of: source, until: deadline, stop: stop, isLate)
            told.append(HandoffSource(agentName: source.agent.displayName, kind: kind, hasSpeech: source.hasSpeech))
        }
        var branch: String?, commit: String?
        switch head {
        case .branch(let name): branch = name
        case .commit(let start): commit = start
        case nil: break
        }
        let name = Agent.codex.displayName
        let stays: OtherConversation? = switch other {
        case .known: .known(agentName: name)
        case .possible: .possible(agentName: name)
        case nil: nil
        }
        let prepared: PreparedHandoff
        do throws(HandoffFailure) {
            prepared = try HandoffText.prepare(
                sources: told, branch: branch, commit: commit,
                files: files.map { ChangedFile(path: $0.path, isCommitted: $0.isCommitted) }, other: stays
            )
        } catch {
            guard !isLate.isSet else { throw AgentFailure(.notGathered) }
            guard case .sourceFailed(let name, _) = error else { throw AgentFailure(.conversationUnreadable) }
            throw AgentFailure(.conversationUnreadable, agent: sources.first { $0.agent.displayName == name }?.agent)
        }
        return HandoffPackage(
            leftOutBeginning: prepared.leftOutBeginning, head: head, emptySources: prepared.emptySources, otherCodex: other
        ) { cursor, limit in
            guard let page = try? prepared.page(after: cursor, limit: limit) else { return nil }
            return HandoffPage(text: page.text, next: page.next, wasCut: page.wasCut)
        }
    }

    /// The time was over, or nobody waited anymore, whoever noticed it first.
    private final class Late: Sendable {
        private let state = Mutex(false)
        var isSet: Bool { state.withLock { $0 } }
        func set() { state.withLock { $0 = true } }
    }

    private static func kind(
        of source: ConversationSource, until deadline: GitCommand.Deadline, stop: GitCommand.Stop, _ late: Late
    ) throws(AgentFailure) -> HandoffSource.Kind {
        switch (source.agent, source.content) {
        case (.claudeCode, .file(let file)): .claude(open: { try file.open() }, until: file.end?.size)
        case (.antigravity, .file(let file)): .antigravity(open: { try file.open() }, until: file.end?.size)
        case (.codex, .parts(let read)):
            .codex { request in
                func isOver() -> Bool { stop.isAsked || deadline.remaining() <= 0 }
                do {
                    guard !isOver() else { throw CancellationError() }
                    return try read(request.cursor, deadline, stop)
                } catch {
                    if error is CancellationError || isOver() { late.set() }
                    throw error
                }
            }
        case (.codex, .file), (.claudeCode, .parts), (.antigravity, .parts):
            throw AgentFailure(.conversationUnreadable, agent: source.agent)
        }
    }
}
