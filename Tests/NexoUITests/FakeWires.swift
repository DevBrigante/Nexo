import Foundation
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI

/// Answers for the service in the tests of the wires. It lets through what the person allows, and says what the test puts here.
@MainActor
final class FakeWires: WireService {
    var onChange: (() -> Void)?
    /// Instead of what the agent of the terminal is.
    var roles: [TerminalID: WireParty.Role] = [:]
    var states: [UUID: WireState] = [:]
    var answer = WireAnswer.allowed
    var cancellation = WireCancellation.cancelled
    var canDisconnect = true, canGoOn = true
    /// The next answer waits for `release`.
    var holdsAnswers = false
    private var held: [CheckedContinuation<Void, Never>] = []

    private(set) var allowed: [Wire] = []
    private(set) var disconnected: [UUID] = []
    private(set) var cancelled: [UUID] = []
    private(set) var resumed: [UUID] = []
    var isHolding: Bool { !held.isEmpty }

    func release() {
        holdsAnswers = false
        held.forEach { $0.resume() }
        held = []
    }

    private func wait() async {
        if holdsAnswers { await withCheckedContinuation { held.append($0) } }
    }

    func role(of terminal: TerminalState) -> WireParty.Role {
        roles[terminal.id] ?? (terminal.agent == nil ? .plainShell : terminal.agent == .antigravity ? .onlyAsks : .asksAndAnswers)
    }

    func state(of wire: UUID) -> WireState? { states[wire] }

    var live: [Wire] { states.values.filter(\.isAllowed).map(\.wire) }

    func allow(_ wire: Wire) async -> WireAnswer {
        allowed.append(wire)
        await wait()
        if answer == .allowed {
            states[wire.id] = WireState(wire: wire)
            onChange?()
        }
        return answer
    }

    func disconnect(_ wire: UUID) async -> Bool {
        disconnected.append(wire)
        await wait()
        guard canDisconnect else { return false }
        states[wire] = nil
        onChange?()
        return true
    }

    func cancel(_ question: UUID) async -> WireCancellation {
        cancelled.append(question)
        await wait()
        for (wire, state) in states {
            guard let i = state.questions.firstIndex(where: { $0.id == question }) else { continue }
            if cancellation == .cancelled { states[wire]?.questions[i].state = .notDelivered(.canceled) }
            if cancellation == .tooLate { states[wire]?.questions[i] = state.questions[i].with(.delivered) }
        }
        onChange?()
        return cancellation
    }

    func goOn(_ wire: UUID) async -> Bool {
        resumed.append(wire)
        await wait()
        if canGoOn { change(wire, access: .open) }
        return canGoOn
    }

    func change(_ wire: UUID, _ questions: [AgentQuestion]? = nil, access: WireState.Access? = nil) {
        if let questions { states[wire]?.questions = questions }
        if let access { states[wire]?.access = access }
        onChange?()
    }
}

extension AgentQuestion {
    /// The one of the design, asked at 14:35.
    static func sample(
        _ asker: TerminalID, _ state: State, id: UUID = UUID(), number: Int = 1, wire: UUID = UUID(),
        text: String = "Revise o botão Voltar com o filtro ativo."
    ) -> AgentQuestion {
        AgentQuestion(id: id, wire: wire, number: number, from: asker, text: text, askedAt: at(14, 35)).with(state)
    }

    /// Delivered at 14:36, when it was.
    func with(_ state: State) -> AgentQuestion {
        var question = self
        question.state = state
        switch state {
        case .waiting, .notDelivered: question.deliveredAt = nil
        case .delivered, .unanswered, .answered: question.deliveredAt = Self.at(14, 36)
        }
        return question
    }

    /// Of some day, in the time of this Mac.
    static func at(_ hour: Int, _ minute: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: hour, minute: minute))!
    }
}
