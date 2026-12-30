import Foundation
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI

/// Answers for the service in the tests of the wires. It lets through what the person allows, and says what the test puts here.
@MainActor
final class FakeWires: WireService {
    var onChange: (() -> Void)?
    var roles: [TerminalID: WireParty.Role] = [:]
    var states: [UUID: WireState] = [:]
    var answer = WireAnswer.allowed
    var cancellation = WireCancellation.cancelled
    var canDisconnect = true
    /// The next answer waits for `release`.
    var holdsAnswers = false
    private var held: [CheckedContinuation<Void, Never>] = []

    private(set) var permissions: [WirePermission] = []
    private(set) var disconnected: [UUID] = []
    private(set) var cancelled: [UUID] = []
    var isHolding: Bool { !held.isEmpty }

    func release() {
        holdsAnswers = false
        held.forEach { $0.resume() }
        held = []
    }

    private func wait() async {
        if holdsAnswers { await withCheckedContinuation { held.append($0) } }
    }

    func role(of terminal: TerminalID) -> WireParty.Role? { roles[terminal] }
    func state(of wire: UUID) -> WireState? { states[wire] }

    func allow(_ permission: WirePermission) async -> WireAnswer {
        permissions.append(permission)
        await wait()
        if answer == .allowed {
            states[permission.wire] = WireState()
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

    func cancel(_ question: UUID, of wire: UUID) async -> WireCancellation {
        cancelled.append(question)
        await wait()
        if cancellation == .cancelled, let i = states[wire]?.questions.firstIndex(where: { $0.id == question }) {
            states[wire]?.questions[i].progress = .notDelivered(.cancelled)
            onChange?()
        }
        return cancellation
    }

    func change(_ wire: UUID, _ questions: [WireQuestion], access: WireState.Access = .open) {
        states[wire] = WireState(access: access, questions: questions)
        onChange?()
    }
}

extension WireQuestion {
    /// The one of the design, asked at 14:35.
    static func sample(
        _ asker: TerminalID, _ progress: Progress, id: UUID = UUID(), number: Int = 14,
        text: String = "Revise o botão Voltar com o filtro ativo."
    ) -> WireQuestion {
        WireQuestion(id: id, number: number, asker: asker, text: text, askedAt: at(14, 35), progress: progress)
    }

    /// Of some day, in the time of this Mac.
    static func at(_ hour: Int, _ minute: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: hour, minute: minute))!
    }
}
