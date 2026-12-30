import Foundation
@testable import NexoProtocol
@testable import NexoUI

/// Answers for the service in the tests of the groups. It lets through what the person allows, and says what the test puts here.
@MainActor
final class FakeGroups: GroupService {
    var onChange: (() -> Void)?
    var onEnd: ((EndedGroup) -> Void)?
    var ledger = GroupLedger() { didSet { if ledger != oldValue { onChange?() } } }
    let project: UUID
    /// Instead of what comes of what the person asks.
    var refusal: GroupAnswer?
    var cancellation = WireCancellation.cancelled
    var works = true
    /// The next answer waits for `release`.
    var holdsAnswers = false
    private var held: [CheckedContinuation<Void, Never>] = []

    private(set) var formed: [AgentGroup] = []
    private(set) var joined: [GroupMember] = []
    private(set) var left: [TerminalID] = []
    private(set) var dissolved: [UUID] = [], resumed: [UUID] = [], erased: [UUID] = [], cancelled: [UUID] = []
    var isHolding: Bool { !held.isEmpty }

    init(project: UUID) { self.project = project }

    func release() {
        holdsAnswers = false
        held.forEach { $0.resume() }
        held = []
    }

    private func wait() async {
        if holdsAnswers { await withCheckedContinuation { held.append($0) } }
    }

    static func role(of agent: Agent?) -> WireRole {
        agent == nil ? .noAgent : agent == .antigravity ? .onlyAsks : .asksAndAnswers
    }

    private func live(_ member: GroupMember) -> LiveMember {
        LiveMember(
            terminal: member.terminal, isOutside: member.isOutside, agent: member.agent, role: Self.role(of: member.agent),
            isAllowed: member.agent != nil
        )
    }

    func form(_ group: AgentGroup) async -> GroupAnswer {
        formed.append(group)
        await wait()
        if let refusal { return refusal }
        let live = LiveGroup(id: group.id, project: project, name: group.name, members: group.members.map(live))
        ledger.apply(live)
        return .done(live)
    }

    func join(_ member: GroupMember, group: UUID) async -> GroupAnswer {
        joined.append(member)
        await wait()
        if let refusal { return refusal }
        guard var known = ledger.active[group]?.live else { return .refused(.gone) }
        if let place = known.members.firstIndex(where: { $0.terminal == member.terminal }) {
            known.members[place] = live(member)
        } else {
            known.members.append(live(member))
        }
        ledger.apply(known)
        return .done(known)
    }

    func leave(_ terminal: TerminalID, group: UUID) async -> GroupExit {
        left.append(terminal)
        await wait()
        guard works else { return .failed }
        change(group) { $0.members.removeAll { $0.terminal == terminal } }
        return .left
    }

    func dissolve(_ group: UUID) async -> Bool {
        dissolved.append(group)
        await wait()
        if works { ledger.forget(group) }
        return works
    }

    func cancel(_ question: UUID) async -> WireCancellation {
        cancelled.append(question)
        await wait()
        return cancellation
    }

    func goOn(_ group: UUID) async -> Bool {
        resumed.append(group)
        await wait()
        if works { change(group) { $0.isPaused = false } }
        return works
    }

    func erase(_ group: UUID) async -> Bool {
        erased.append(group)
        await wait()
        if works { ledger.forget(group) }
        return works
    }

    // MARK: What the service tells by itself

    func change(_ group: UUID, _ change: (inout LiveGroup) -> Void) {
        guard var live = ledger.active[group]?.live else { return }
        change(&live)
        ledger.apply(live)
    }

    /// Another agent is in this terminal, and the person has not allowed it.
    func put(_ agent: Agent?, in terminal: TerminalID, of group: UUID) {
        change(group) { live in
            guard let place = live.members.firstIndex(where: { $0.terminal == terminal }) else { return }
            live.members[place].agent = agent
            live.members[place].role = Self.role(of: agent)
            live.members[place].isAllowed = false
        }
    }

    func end(
        _ group: UUID, as reason: GroupEnding = .terminalClosed, hasConversation: Bool, at date: Date = AgentQuestion.at(14, 52)
    ) {
        guard let live = ledger.active[group]?.live else { return }
        let ended = EndedGroup(
            id: group, project: live.project, name: live.name, reason: reason, endedAt: date, hasConversation: hasConversation
        )
        ledger.end(ended)
        onEnd?(ended)
    }
}

extension GroupSpeaker {
    init(_ terminal: TerminalID, _ agent: Agent, _ branch: String? = "feat/filtros", folder: String = "filtros") {
        self.init(terminal: terminal, agent: agent, folder: folder, branch: branch)
    }
}

extension GroupQuestion {
    /// Asked at 14:35, and delivered at 14:36 when it was.
    static func sample(
        _ from: GroupSpeaker, _ receipts: [(GroupSpeaker, AgentQuestion.State)], in group: UUID = UUID(), id: UUID = UUID(),
        number: Int = 1, isToAll: Bool = false, text: String = "Alguém mexeu na troca de loja?"
    ) -> GroupQuestion {
        GroupQuestion(
            id: id, group: group, number: number, from: from, text: text, askedAt: AgentQuestion.at(14, 35), isToAll: isToAll,
            receipts: receipts.map { speaker, state in
                let isSent = switch state {
                case .waiting, .notDelivered: false
                case .delivered, .unanswered, .answered: true
                }
                return GroupReceipt(to: speaker, deliveredAt: isSent ? AgentQuestion.at(14, 36) : nil, state: state)
            }
        )
    }
}
