import Foundation
import NexoCanvas
import NexoProtocol

/// Who carries what goes through the wires. The window only shows what this says, and gives it what the person decided: whether
/// something may pass is checked on the other side, every time. Without one, the canvas has no ports and no wires.
@MainActor
protocol WireService: AnyObject {
    /// Any of what follows is another one.
    var onChange: (() -> Void)? { get set }
    /// `nil` while it is not known, and then no wire leaves this terminal nor gets to it.
    func role(of terminal: TerminalID) -> WireParty.Role?
    /// `nil` for a wire that lets nothing through, because the person did not allow it since the service started.
    func state(of wire: UUID) -> WireState?
    func allow(_ permission: WirePermission) async -> WireAnswer
    /// Nothing else goes through it. What waited there and what was said are gone, and the two terminals go on. False when it
    /// could not be done.
    func disconnect(_ wire: UUID) async -> Bool
    func cancel(_ question: UUID, of wire: UUID) async -> WireCancellation
}

/// What the person confirmed. With another agent in one of the terminals by then, it is worth nothing.
struct WirePermission: Equatable, Sendable {
    let wire: UUID
    let source, target: TerminalID
    let sourceAgent, targetAgent: Agent
    /// The target may ask too.
    let goesBothWays: Bool
}

enum WireAnswer: Sendable { case allowed, refused, failed }

enum WireCancellation: Sendable {
    case cancelled
    /// The other agent already had it.
    case tooLate
    case failed
}

struct WireState: Equatable, Sendable {
    enum Access: Sendable {
        case open
        /// The other side did not take the connection.
        case refused
        /// Another agent is in one of the terminals, and it did not get the permission of the one before it.
        case agentChanged
    }

    var access = Access.open
    /// From the oldest to the newest.
    var questions: [WireQuestion] = []
}

struct WireQuestion: Equatable, Identifiable, Sendable {
    enum Progress: Equatable, Sendable {
        /// The other agent is busy.
        case waiting
        case delivered(at: Date)
        /// With what it wrote so far.
        case answering(String, deliveredAt: Date)
        case answered(WireReply)
        /// The time for an answer is over. One may still come.
        case unanswered(deliveredAt: Date)
        case notDelivered(Reason)
        /// Nobody knows whether the other agent has it.
        case unconfirmed
    }

    enum Reason: Sendable {
        case cancelled, targetClosed, sourceClosed, otherConversation
        /// Too many in a row, without the person.
        case tooMany
    }

    let id: UUID
    /// The first one of the wire is 1.
    let number: Int
    let asker: TerminalID
    let text: String
    let askedAt: Date
    var progress: Progress
}

struct WireReply: Equatable, Sendable {
    let text: String
    let at: Date
    /// It came when nobody waited for it anymore.
    var isLate = false
    var files: [WireFile] = []
}

/// A file that an answer talks about.
struct WireFile: Equatable, Hashable, Sendable {
    /// As the agent wrote it.
    let name: String
    var line: Int?
    /// The whole path. `nil` when it is not there anymore.
    let path: String?
}
