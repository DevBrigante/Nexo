import Foundation
import NexoProtocol

/// Who carries what goes through the groups. As with `WireService`, the window only shows what this says, and gives it what the
/// person decided. Without one, no group can be made or seen.
@MainActor
protocol GroupService: AnyObject {
    /// `ledger` is another one.
    var onChange: (() -> Void)? { get set }
    /// This one ended now, or had ended when the window came and still has a conversation.
    var onEnd: ((EndedGroup) -> Void)? { get set }
    var ledger: GroupLedger { get }
    func form(_ group: AgentGroup) async -> GroupAnswer
    /// Also for the agent that is now in a terminal that was already there.
    func join(_ member: GroupMember, group: UUID) async -> GroupAnswer
    /// With no service there, the next one hears of this and of what follows before anything else.
    func leave(_ terminal: TerminalID, group: UUID) async -> GroupExit
    /// What waited there and what was said are gone, and the terminals go on. False when it could not be done.
    func dissolve(_ group: UUID) async -> Bool
    /// Of a message to all, only for the ones that it still waits for.
    func cancel(_ question: UUID) async -> WireCancellation
    /// After a pause. False when it could not be done.
    func goOn(_ group: UUID) async -> Bool
    /// What was said in one that ended. False when it could not be done.
    func erase(_ group: UUID) async -> Bool
}

enum GroupAnswer: Equatable, Sendable {
    case done(LiveGroup)
    case refused(GroupDenial)
    case failed
}

enum GroupExit: Sendable {
    case left
    /// Only one would be left, and nothing changed.
    case wouldEnd
    case failed
}

/// What the service told of the groups. Only in memory, and gone with the connection.
struct GroupLedger: Equatable, Sendable {
    struct Active: Equatable, Sendable {
        var live: LiveGroup
        /// From the oldest to the newest.
        var questions: [GroupQuestion] = []
    }

    struct Ended: Equatable, Sendable {
        var group: EndedGroup
        var questions: [GroupQuestion] = []
    }

    /// Of the questions that are settled, as many as the service keeps.
    static let kept = 50
    private(set) var active: [UUID: Active] = [:]
    /// Only the ones with a conversation.
    private(set) var ended: [UUID: Ended] = [:]

    /// Whatever is told again, as with another list, changes nothing.
    mutating func apply(_ live: LiveGroup) {
        active[live.id, default: Active(live: live)].live = live
        ended[live.id] = nil
    }

    mutating func apply(_ question: GroupQuestion) {
        if active[question.group] != nil {
            Self.put(question, in: &active[question.group]!.questions)
        } else if ended[question.group] != nil {
            Self.put(question, in: &ended[question.group]!.questions)
        }
    }

    private static func put(_ question: GroupQuestion, in questions: inout [GroupQuestion]) {
        if let place = questions.firstIndex(where: { $0.id == question.id }) {
            questions[place] = question
        } else {
            let place = questions.firstIndex { $0.number > question.number } ?? questions.endIndex
            questions.insert(question, at: place)
        }
        while questions.count > kept, let oldest = questions.dropLast().firstIndex(where: { !$0.isOpen }) {
            questions.remove(at: oldest)
        }
    }

    mutating func end(_ group: EndedGroup) {
        let questions = active.removeValue(forKey: group.id)?.questions ?? ended[group.id]?.questions ?? []
        ended[group.id] = group.hasConversation ? Ended(group: group, questions: questions) : nil
    }

    /// The service does not know it anymore, or what was said in it.
    mutating func forget(_ group: UUID) {
        active[group] = nil
        ended[group] = nil
    }
}

extension GroupQuestion {
    /// Something is still to come from one of them.
    var isOpen: Bool { receipts.contains { $0.state.isOpen } }
}

/// The service of the terminals, for the groups.
@MainActor
final class ConnectedGroups: GroupService {
    private let connection: ServiceConnection
    /// For each answer. A service that does not give one never holds the window.
    private let limit: Duration
    var onChange: (() -> Void)?
    var onEnd: ((EndedGroup) -> Void)?

    init(_ connection: ServiceConnection, limit: Duration = .seconds(5)) {
        self.connection = connection
        self.limit = limit
        connection.onGroupsChange = { [weak self] in self?.onChange?() }
        connection.onGroupEnd = { [weak self] in self?.onEnd?($0) }
    }

    var ledger: GroupLedger { connection.groups }

    func form(_ group: AgentGroup) async -> GroupAnswer {
        await answer(of: group.id) { try await $0.form(group) } orUndo: { .group(group.id) }
    }

    func join(_ member: GroupMember, group: UUID) async -> GroupAnswer {
        let isThere = ledger.active[group]?.live.members.contains { $0.terminal == member.terminal } == true
        // One that was there stays, without the permission of who is in it now.
        return await answer(of: group) { try await $0.join(member, group: group) }
            orUndo: { isThere ? nil : .member(member.terminal, group: group) }
    }

    /// Without an answer, it may still be done after the person was told that it was not.
    private func answer(
        of group: UUID, _ ask: @escaping @Sendable (NexoClient) async throws -> GroupOutcome, orUndo undo: () -> Cut?
    ) async -> GroupAnswer {
        guard let client = await connection.clientAfterCuts(of: group, within: limit) else { return .failed }
        let outcome = await ServiceConnection.race(limit) { try? await ask(client) } ?? nil
        switch outcome {
        // The events tell the ledger of it, in the order of the service.
        case .done(let live): return .done(live)
        case .refused(let denial): return .refused(denial)
        case nil:
            if let undo = undo() { connection.owe(undo) }
            return .failed
        }
    }

    func leave(_ terminal: TerminalID, group: UUID) async -> GroupExit {
        switch await connection.cut(.member(terminal, group: group), within: limit) {
        case .done: .left
        case .wouldEnd: .wouldEnd
        case .refused: .failed
        }
    }

    func dissolve(_ group: UUID) async -> Bool {
        await connection.cut(.group(group), within: limit) == .done
    }

    /// A group that ended has nothing else to take away.
    func erase(_ group: UUID) async -> Bool { await dissolve(group) }

    func cancel(_ question: UUID) async -> WireCancellation {
        guard let client = connection.client else { return .failed }
        let isCancelled = await ServiceConnection.race(limit) { try? await client.cancel(question: question) } ?? nil
        return isCancelled.map { $0 ? .cancelled : .tooLate } ?? .failed
    }

    func goOn(_ group: UUID) async -> Bool {
        guard let client = connection.client else { return false }
        return await ServiceConnection.race(limit) { (try? await client.goOn(group: group)) == true } ?? false
    }
}
