import Foundation
import NexoHandoff
import NexoProtocol

/// Hands the conversations that were found to `NexoHandoff`, and what it wrote to the door.
struct ConversationWriter: HandoffWriting {
    func prepare(
        sources: [ConversationSource], head: HandoffHead?, files: [HandoffFile], until deadline: GitCommand.Deadline,
        stop: GitCommand.Stop
    ) throws(AgentFailure) -> HandoffPackage {
        var told: [HandoffSource] = []
        for source in sources {
            told.append(HandoffSource(agentName: source.agent.displayName, kind: try Self.kind(of: source, until: deadline, stop: stop)))
        }
        var branch: String?, commit: String?
        switch head {
        case .branch(let name): branch = name
        case .commit(let start): commit = start
        case nil: break
        }
        let prepared: PreparedHandoff
        do throws(HandoffFailure) {
            prepared = try HandoffText.prepare(
                sources: told, branch: branch, commit: commit,
                files: files.map { ChangedFile(path: $0.path, isCommitted: $0.isCommitted) }
            )
        } catch {
            guard case .sourceFailed(let name, _) = error else { throw AgentFailure(.conversationUnreadable) }
            throw AgentFailure(.conversationUnreadable, agent: sources.first { $0.agent.displayName == name }?.agent)
        }
        return HandoffPackage(leftOutBeginning: prepared.leftOutBeginning, head: head) { cursor, limit in
            guard let page = try? prepared.page(after: cursor, limit: limit) else { return nil }
            return HandoffPage(text: page.text, next: page.next, wasCut: page.wasCut)
        }
    }

    private static func kind(
        of source: ConversationSource, until deadline: GitCommand.Deadline, stop: GitCommand.Stop
    ) throws(AgentFailure) -> HandoffSource.Kind {
        switch (source.agent, source.content) {
        case (.claudeCode, .file(let file)): .claude(file: file)
        case (.antigravity, .file(let file)): .antigravity(file: file)
        case (.codex, .parts(let read)):
            .codex { request in
                guard !stop.isAsked, deadline.remaining() > 0 else { throw CancellationError() }
                return try read(request.cursor, deadline, stop)
            }
        case (.codex, .file), (.claudeCode, .parts), (.antigravity, .parts):
            throw AgentFailure(.conversationUnreadable, agent: source.agent)
        }
    }
}
