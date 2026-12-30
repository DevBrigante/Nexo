import Foundation
import NexoCanvas
import NexoProtocol

/// Who carries what goes through the wires. The window only shows what this says, and gives it what the person decided: whether
/// something may pass is checked on the other side, every time. Without one, the canvas has no ports and no wires.
@MainActor
protocol WireService: AnyObject {
    /// Any of what follows is another one.
    var onChange: (() -> Void)? { get set }
    func role(of terminal: TerminalState) -> WireParty.Role
    /// `nil` for a wire that carries nothing and has nothing to show, as one that came back with the project.
    func state(of wire: UUID) -> WireState?
    /// Every wire that may let something through, whether or not the canvas has it.
    var live: [Wire] { get }
    func allow(_ wire: Wire) async -> WireAnswer
    /// Nothing else goes through it. What waited there and what was said are gone, and the two terminals go on. False when it
    /// could not be done.
    func disconnect(_ wire: UUID) async -> Bool
    func cancel(_ question: UUID) async -> WireCancellation
    /// After a pause. False when it could not be done.
    func goOn(_ wire: UUID) async -> Bool
}

enum WireAnswer: Equatable, Sendable {
    case allowed
    /// The one in a terminal is not the one that the person saw.
    case agentChanged
    /// The agent in this terminal cannot be connected. `nil` when the service does not say which one.
    case refused(TerminalID?)
    case tooMany
    case failed
}

enum WireCancellation: Sendable {
    case cancelled
    /// It had already gone to the other agent.
    case tooLate
    case failed
}

/// A wire that the person allowed, and what went through it.
struct WireState: Equatable, Sendable {
    enum Access: Equatable, Sendable {
        case open
        /// Too many messages without the person. It goes on when they say so, or send something in one of the terminals.
        case paused
        /// An agent left, or another one came. Nobody got its permission. `left` is the terminal where that was, once it is known.
        case over(left: TerminalID?)
    }

    /// With the agents that the person connected, which may not be there anymore.
    var wire: Wire
    var access = Access.open
    /// From the oldest to the newest.
    var questions: [AgentQuestion] = []

    var isAllowed: Bool { if case .over = access { false } else { true } }
    var ends: [WireEnd] { [wire.first, wire.second] }
}

/// What the service told of the wires, by their ids. Only in memory, and gone with the connection.
struct WireLedger: Equatable, Sendable {
    /// Of the ones that are settled, as many as the service keeps.
    static let kept = 50
    private(set) var states: [UUID: WireState] = [:]

    /// Whatever is told again, as with another list, changes nothing.
    mutating func apply(_ live: LiveWire) {
        let known = states[live.wire.id].flatMap { $0.isAllowed ? $0.questions : nil }
        states[live.wire.id] = WireState(wire: live.wire, access: live.isPaused ? .paused : .open, questions: known ?? [])
    }

    mutating func apply(_ question: AgentQuestion) {
        guard var state = states[question.wire], state.isAllowed else { return }
        if let place = state.questions.firstIndex(where: { $0.id == question.id }) {
            state.questions[place] = question
        } else {
            let place = state.questions.firstIndex { $0.number > question.number } ?? state.questions.endIndex
            state.questions.insert(question, at: place)
        }
        while state.questions.count > Self.kept, let oldest = state.questions.dropLast().firstIndex(where: { !$0.state.isOpen }) {
            state.questions.remove(at: oldest)
        }
        states[question.wire] = state
    }

    /// With an agent that left, the person still reads what was said, until they connect again or take the wire away.
    mutating func end(_ wire: UUID, _ reason: WireEnding, among terminals: [TerminalState]) {
        if reason == .agentChanged { states[wire]?.access = .over(left: nil) } else { states[wire] = nil }
        look(at: terminals)
    }

    mutating func look(at terminals: [TerminalState]) {
        for (id, state) in states {
            guard case .over(let left) = state.access else { continue }
            let agents = Dictionary(terminals.map { ($0.id, $0.agent) }, uniquingKeysWith: { $1 })
            guard state.ends.allSatisfy({ agents[$0.terminal] != nil }) else {
                states[id] = nil
                continue
            }
            // The first one that left is why it stopped, whoever comes there later.
            guard left == nil else { continue }
            states[id]?.access = .over(left: state.ends.first { agents[$0.terminal] != .some($0.agent) }?.terminal)
        }
    }

    mutating func forget(_ wire: UUID) { states[wire] = nil }
}

/// The service of the terminals, for the wires.
@MainActor
final class ConnectedWires: WireService {
    private let connection: ServiceConnection
    /// For each answer. A service that does not give one never holds the window.
    private let limit: Duration
    var onChange: (() -> Void)?

    init(_ connection: ServiceConnection, limit: Duration = .seconds(5)) {
        self.connection = connection
        self.limit = limit
        connection.onWiresChange = { [weak self] in self?.onChange?() }
    }

    func role(of terminal: TerminalState) -> WireParty.Role {
        switch terminal.wireRole {
        case .noAgent: .plainShell
        case .onlyAsks: .onlyAsks
        case .notLinked: .notLinked
        case .asksAndAnswers: .asksAndAnswers
        }
    }

    func state(of wire: UUID) -> WireState? { connection.wires.states[wire] }

    var live: [Wire] { connection.wires.states.values.filter(\.isAllowed).map(\.wire) }

    func allow(_ wire: Wire) async -> WireAnswer {
        var outcome = await connect(wire)
        // One that the canvas does not have, and that would let something through without anybody seeing it. What the person
        // allowed now takes its place.
        if case .exists(let other)? = outcome, other != wire.id {
            guard await disconnect(other) else { return .failed }
            outcome = await connect(wire)
        }
        switch outcome {
        case .connected: return .allowed
        case .refused(let denial, let terminal): return Self.answer(to: denial, terminal)
        case .exists, nil: return .failed
        }
    }

    private static func answer(to denial: WireDenial, _ terminal: TerminalID?) -> WireAnswer {
        switch denial {
        case .agentChanged: .agentChanged
        case .cannotReceive, .codexNotLinked: .refused(terminal)
        case .tooMany: .tooMany
        // The window does not offer these. It may have been late to hear that a terminal was gone.
        case .sameTerminal, .unknownTerminal, .otherProject, .nothingAllowed: .failed
        }
    }

    private func connect(_ wire: Wire) async -> WireOutcome? {
        guard let client = connection.client else { return nil }
        let isNew = connection.wires.states[wire.id]?.isAllowed != true
        let outcome = await ServiceConnection.race(limit) { try? await client.connect(wire) } ?? nil
        // It may still be made, after the person was told that it was not.
        if outcome == nil, isNew { client.post(.disconnectWire(wire.id)) }
        return outcome
    }

    func disconnect(_ wire: UUID) async -> Bool {
        // There is nobody to ask. If the service still has it, the canvas shows it again as soon as the service is back.
        guard let client = connection.client else { return true }
        let isDone = await ServiceConnection.race(limit) {
            do {
                _ = try await client.disconnect(wire: wire)
                return true
            } catch {
                return error as? NexoError == .channelClosed
            }
        } ?? false
        // The service does not tell of one that it had already ended.
        if isDone { connection.forget(wire: wire) }
        return isDone
    }

    func cancel(_ question: UUID) async -> WireCancellation {
        guard let client = connection.client else { return .failed }
        let isCancelled = await ServiceConnection.race(limit) { try? await client.cancel(question: question) } ?? nil
        return isCancelled.map { $0 ? .cancelled : .tooLate } ?? .failed
    }

    func goOn(_ wire: UUID) async -> Bool {
        guard let client = connection.client else { return false }
        return await ServiceConnection.race(limit) { (try? await client.goOn(wire: wire)) == true } ?? false
    }
}
