import Foundation

/// One of the two sides of a wire: a terminal, with the agent that the person saw there.
public struct WireEnd: Codable, Hashable, Sendable {
    public var terminal: TerminalID
    public var agent: Agent

    public init(terminal: TerminalID, agent: Agent) {
        self.terminal = terminal
        self.agent = agent
    }
}

/// What a terminal may be in a wire, by the agent that is in it now.
public enum WireRole: String, Codable, CaseIterable, Sendable {
    case noAgent
    /// Nobody can hand it a question.
    case onlyAsks
    /// A Codex that was not opened with `nexo codex`: only a linked one asks and answers.
    case notLinked
    case asksAndAnswers
}

/// What lets the agents of two terminals ask each other something. The person allows each direction by itself, and without a wire
/// nothing goes from one to the other. It is for those two agents, as they are now: whoever comes after them has nothing of it.
public struct Wire: Codable, Equatable, Sendable {
    public var id: UUID
    public var first: WireEnd
    public var second: WireEnd
    /// Whether the agent of the first may ask the one of the second, and the other way around. An answer needs only the question.
    public var firstAsks: Bool
    public var secondAsks: Bool

    public init(id: UUID, first: WireEnd, second: WireEnd, firstAsks: Bool, secondAsks: Bool) {
        self.id = id
        self.first = first
        self.second = second
        self.firstAsks = firstAsks
        self.secondAsks = secondAsks
    }
}

/// A wire as it is now.
public struct LiveWire: Codable, Equatable, Sendable {
    public var wire: Wire
    /// Too many messages went by without the person. What is asked waits until they send something in one of the two terminals, or say
    /// so. An answer still goes by.
    public var isPaused: Bool

    public init(wire: Wire, isPaused: Bool = false) {
        self.wire = wire
        self.isPaused = isPaused
    }
}

/// Why there is no wire. Nothing was sent.
public enum WireDenial: String, Codable, CaseIterable, Sendable {
    case sameTerminal
    /// One of them is not open, or only shows its text.
    case unknownTerminal
    case otherProject
    /// The agent in one of them is not the one that the person saw, or there is none.
    case agentChanged
    /// The agent that would be asked cannot receive a question.
    case cannotReceive
    /// A Codex that was not opened with `nexo codex`.
    case codexNotLinked
    /// No direction was allowed.
    case nothingAllowed
    case tooMany
}

public enum WireOutcome: Codable, Equatable, Sendable {
    case connected(LiveWire)
    /// These two already have this one. Nothing changed in it.
    case exists(UUID)
    /// `terminal` is the one that it is about, when it is about one.
    case refused(WireDenial, terminal: TerminalID?)
}

/// What a wire took with it. Its questions and answers are gone from the service.
public struct WireCut: Codable, Equatable, Sendable {
    /// The questions without an answer that had already gone to the other agent, or were on their way. They cannot be taken back,
    /// and an answer to them goes nowhere.
    public var alreadyGone: [UUID]

    public init(alreadyGone: [UUID] = []) { self.alreadyGone = alreadyGone }
}

/// Why a wire is not there anymore. What it had is gone too, and connecting again asks for everything again.
public enum WireEnding: String, Codable, CaseIterable, Sendable {
    case disconnected
    case terminalClosed
    /// Another agent, or the same one opened again, or none.
    case agentChanged
    /// Nobody would see what goes by.
    case noWindow
    case serviceEnding
}

/// One question of an agent to another. Only in memory, for as long as the wire. A `GroupQuestion` has these same states.
public struct AgentQuestion: Codable, Equatable, Sendable {
    public enum Waiting: String, Codable, CaseIterable, Sendable {
        /// The agent is working, or the person is.
        case busy
        /// It cannot be told that something waits: it did not end any turn yet since it opened, or has no helper of Nexo.
        case notListening
        /// The wire or the group is paused.
        case paused
        /// Its conversation is also open in another terminal, and nobody could tell which of the two would hear it.
        case openElsewhere
    }

    public enum Undelivered: String, Codable, CaseIterable, Sendable {
        /// By the person.
        case canceled
        /// The agent that asked did not wait for it to go.
        case askerGaveUp
        /// The half hour went by.
        case timedOut
        /// The person went to another conversation, where it was asked or where it would go.
        case conversationChanged
        /// This direction is not allowed anymore.
        case notAllowed
        /// That agent does not take what Nexo has to say to it.
        case refused
        // The ones that follow are only of a group, which goes on without one of its terminals. A wire ends then.
        /// The terminal where it would go closed, or the agent left it.
        case receiverGone
        /// The same, of who asked.
        case askerGone
        /// One of the other terminals closed, and with only one left there is no group.
        case groupOver
        /// In a message to all: this one already waits for who asked, maybe through others.
        case wouldGoAround
        /// In a message to all: too many questions wait for this one.
        case queueFull
    }

    public enum Unanswered: String, Codable, CaseIterable, Sendable {
        /// The turn is over, and nothing came.
        case turnEnded
        case timedOut
        case conversationChanged
        /// It may not even have arrived.
        case notConfirmed
        /// Only of a group: one of the two is not in it anymore, and an answer goes nowhere.
        case cut
    }

    public enum State: Codable, Equatable, Sendable {
        case waiting(Waiting)
        case delivered
        /// It was delivered, and the answer may still come, except after `cut`.
        case unanswered(Unanswered)
        /// With `isLate`, after the half hour.
        case answered(String, at: Date, isLate: Bool)
        case notDelivered(Undelivered)

        /// Its answer is still expected.
        public var isOpen: Bool {
            switch self {
            case .waiting, .delivered: true
            case .unanswered, .answered, .notDelivered: false
            }
        }
    }

    public var id: UUID
    public var wire: UUID
    /// Of all the ones of the wire. The first one is 1.
    public var number: Int
    /// The terminal of who asks. The other one is the other side of the wire.
    public var from: TerminalID
    public var text: String
    public var askedAt: Date
    /// When it went, also for one that may not have arrived.
    public var deliveredAt: Date?
    public var state: State

    public init(
        id: UUID, wire: UUID, number: Int, from: TerminalID, text: String, askedAt: Date, deliveredAt: Date? = nil,
        state: State = .waiting(.busy)
    ) {
        self.id = id
        self.wire = wire
        self.number = number
        self.from = from
        self.text = text
        self.askedAt = askedAt
        self.deliveredAt = deliveredAt
        self.state = state
    }
}

// MARK: What the agents hear

/// What an agent calls another one by, or a whole group: eight digits of a random id. It only means something among the ones that the
/// agent may ask, and two that look the same there are nobody.
public struct AgentTag: Hashable, Sendable {
    public let value: String

    public init(of id: UUID) { value = String(id.uuidString.prefix(8)).lowercased() }

    /// `nil` for anything else.
    public init?(_ text: String) {
        guard text.utf8.count == 8, text.utf8.allSatisfy({
            (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0)
        }) else { return nil }
        value = text.lowercased()
    }
}

extension AgentTag: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let tag = AgentTag(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a tag")
        }
        self = tag
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// The agent on the other side of a wire, or another one of a group, for the one on this side. One that is on both comes twice, each
/// time with another `id`.
public struct ConnectedAgent: Codable, Equatable, Sendable {
    /// All there is to call it by. Names repeat.
    public var id: AgentTag
    public var agent: Agent
    /// Only the name of the folder.
    public var folder: String
    public var branch: String?
    /// Whether this side may ask, and whether the other one may.
    public var mayAsk: Bool
    public var mayBeAsked: Bool

    public init(id: AgentTag, agent: Agent, folder: String, branch: String?, mayAsk: Bool, mayBeAsked: Bool) {
        self.id = id
        self.agent = agent
        self.folder = folder
        self.branch = branch
        self.mayAsk = mayAsk
        self.mayBeAsked = mayBeAsked
    }
}

/// A question that was delivered to this agent and that it did not answer.
public struct ReceivedQuestion: Codable, Equatable, Sendable {
    public var id: UUID
    public var from: ConnectedAgent
    public var text: String

    public init(id: UUID, from: ConnectedAgent, text: String) {
        self.id = id
        self.from = from
        self.text = text
    }
}

/// A group that this agent may ask, from inside or from outside.
public struct ConnectedGroup: Codable, Equatable, Sendable {
    /// Whoever asks this one asks all the others in it.
    public var id: AgentTag
    public var name: String
    /// Only the ones that may be asked now, and never the one that this is told to.
    public var agents: [ConnectedAgent]

    public init(id: AgentTag, name: String, agents: [ConnectedAgent]) {
        self.id = id
        self.name = name
        self.agents = agents
    }
}

/// How the question of an agent is, for that agent.
public struct AskedQuestion: Codable, Equatable, Sendable {
    public var id: UUID
    public var to: ConnectedAgent
    public var state: AgentQuestion.State

    public init(id: UUID, to: ConnectedAgent, state: AgentQuestion.State) {
        self.id = id
        self.to = to
        self.state = state
    }
}
