import Foundation

/// Where the folder of a terminal is in its repository.
public enum HandoffHead: Codable, Hashable, Sendable {
    /// As the text says it, letter by letter: without what is not seen, and with the end cut when it is too long.
    case branch(String)
    /// Its start, when there is no branch.
    case commit(String)
}

/// Before what was said to the agents of a terminal goes to the next one there, which is of another company. The text is already
/// written and does not change anymore, and it is not in here: it leaves the service only with a yes, and only to that agent.
public struct HandoffQuestion: Codable, Equatable, Sendable {
    /// Of this question. An answer to another one, also an earlier one of the same terminal, does not count.
    public var id: UUID
    public var terminal: TerminalID
    /// Whose conversations would go, from the oldest to the newest.
    public var from: [Agent]
    /// Who asked for them.
    public var to: Agent
    /// What the text says of it. `nil` outside Git, and then nothing is said of files either.
    public var head: HandoffHead?
    /// Only the most recent part fits, and the beginning stays.
    public var leftOutBeginning: Bool
    /// The agents that were there and that nobody followed. There may be a conversation of them that stays.
    public var mayMiss: [Agent]

    public init(
        id: UUID, terminal: TerminalID, from: [Agent], to: Agent, head: HandoffHead? = nil, leftOutBeginning: Bool,
        mayMiss: [Agent] = []
    ) {
        self.id = id
        self.terminal = terminal
        self.from = from
        self.to = to
        self.head = head
        self.leftOutBeginning = leftOutBeginning
        self.mayMiss = mayMiss
    }
}

/// Nothing of what was said in a terminal went to the agent that asked for it, because Nexo cannot vouch for the text, or
/// could not put it together. The person was asked nothing, and hears of it here.
public struct HandoffRefusal: Codable, Hashable, Sendable {
    public enum Reason: String, Codable, CaseIterable, Sendable {
        /// Nobody can tell which conversation was of this terminal.
        case unknown
        /// The same, until the person opens the earlier agent here again and goes back to that conversation.
        case toResume
        case unreadable
        /// It was open in two terminals at once. Closing one of them does not take apart what was said in each.
        case shared
        /// Something else that goes in the text could not be read, or the text was not ready in time.
        case notGathered
    }

    public var terminal: TerminalID
    /// The earlier agents that it is about, from the oldest to the newest. None when that is not known.
    public var from: [Agent]
    /// Who asked.
    public var to: Agent
    public var reason: Reason

    public init(terminal: TerminalID, from: [Agent], to: Agent, reason: Reason) {
        self.terminal = terminal
        self.from = from
        self.to = to
        self.reason = reason
    }
}

/// All that an agent may ask for, in the socket of the agents. It has nothing in common with `Request`, which is of the window:
/// whoever comes in through there cannot even name a terminal.
public enum AgentRequest: Equatable, Sendable {
    /// What was said to the agents that were in this terminal before. Without a `cursor`, from the most recent.
    case previousContext(cursor: String?)
    /// Which conversation the agent itself is in now. Only of Antigravity, which leaves it in no file. With `hasStarted`,
    /// something was already said in it.
    case conversation(id: UUID, hasStarted: Bool)
    /// The agents that this one may ask, by a wire or in a group, and what it was asked and still has no answer.
    case connectedAgents
    /// Asks this agent, or all the others of this group. Without `to`, the only agent that may be asked. The answer to this waits for the
    /// ones of the agents, for as long as there is time.
    case ask(to: AgentTag?, text: String)
    /// Goes on waiting for the answer to a question that this same agent asked.
    case readAnswer(UUID)
    case answer(UUID, text: String)
    /// Waits for a question to this agent, for as long as it takes. Only of the hook of Claude Code, at the end of a turn.
    case listen

    public static let maxCursor = 512
    /// Of a question and of an answer, in UTF-8: the same as one speech in what goes to the next agent of a terminal. A larger one
    /// is refused whole.
    public static let maxText = 64 << 10
}

public enum AgentRefusal: String, Codable, CaseIterable, Sendable {
    case invalidRequest
    /// The service is of another version than the helper.
    case versionMismatch
    /// The request came from no terminal of this service, or not from an agent.
    case unrecognized
    case tooMany
    /// Another request of this terminal still waits for the person.
    case alreadyAsking
    /// Nobody to ask.
    case noWindow
    /// The question is still on the screen, and a later yes counts for the next request.
    case noAnswer
    case denied
    /// Nobody can tell which conversation of an earlier agent was of this terminal.
    case conversationUnknown
    /// The same, until the person opens that agent here again and goes back to the conversation.
    case conversationToResume
    case conversationUnreadable
    /// It was open in two terminals at once, and nobody can tell what was said in each.
    case conversationShared
    /// Git did not tell where the folder is, or which files changed.
    case filesUnreadable
    /// The text was not ready in time.
    case notGathered
    /// Of no text that this agent may have now.
    case cursorExpired
    case unavailable
    case serviceEnding
    /// No wire and no group lets this agent do that.
    case notConnected
    /// Nobody can tell which conversation the one who asks is in, and so who may read the answer.
    case askerUnknown
    /// More than one agent may be asked, and the request does not say which, or what it says is of more than one.
    case severalConnected
    case textEmpty
    case textTooLong
    /// The other agent already waits for this one, maybe through others.
    case wouldGoAround
    /// Too many questions wait for that agent.
    case queueFull
    /// It was for all in a group, and none of them can be asked now.
    case nobodyInGroup
    /// Of no question that this agent asked or got, or of one that went away with its wire.
    case questionUnknown
    case alreadyAnswered
}

public enum AgentAnswer: Equatable, Sendable {
    /// With `next`, there is more. `wasCut` when something that belongs here is in no page.
    case page(text: String, next: String?, wasCut: Bool)
    /// No other agent said anything in this terminal.
    case nothingEarlier
    /// The conversation is known.
    case noted
    /// The ones by wire first, and then each group with its own.
    case agents([ConnectedAgent], groups: [ConnectedGroup] = [], questions: [ReceivedQuestion])
    /// The question as it is now. With an answer, or when there will be none for now.
    case asked(AskedQuestion)
    /// The same, of one to all in a group: one for each that it was for, all with the `id` of the question.
    case askedAll([AskedQuestion])
    /// What the agent reads as it wakes. It only counts as delivered after `AgentMessage.taken`.
    case woken(String)
    /// `agent` is the earlier one that it is about.
    case refused(AgentRefusal, agent: Agent? = nil)
}

/// What goes through the socket of the agents: one request and one answer in each connection.
///
/// The version comes first and by itself. A helper stays alive through an update of the app, and has to be told so.
public enum AgentMessage {
    /// Of the body of a frame, in the direction of the service and back.
    public static let requestLimit = 512 << 10
    /// The largest one is of a question to all in a group, with an answer of each.
    public static let answerLimit = 4 << 20

    /// The hook got the question, and is about to show it.
    public static let taken = Frame(kind: .control, body: Data(#"{"taken":true}"#.utf8))

    /// Whether it is of who only waits for a question, whatever its version is.
    public static func isListening(_ frame: Frame) -> Bool {
        frame.kind == .control && (try? JSONDecoder().decode(Listening.self, from: frame.body))?.listen != nil
    }

    public static func encode(_ request: AgentRequest, version: Int = protocolVersion) throws -> Frame {
        switch request {
        case .previousContext(let cursor):
            return try frame(Asked(version: version, previousContext: Position(cursor: cursor)))
        case .conversation(let id, let hasStarted):
            return try frame(Told(version: version, conversation: .init(id: id.uuidString.lowercased(), hasStarted: hasStarted)))
        case .connectedAgents: return try frame(Wired(version: version, connectedAgents: Nothing()))
        case .ask(let to, let text): return try frame(Wired(version: version, ask: .init(to: to, text: text)))
        case .readAnswer(let id): return try frame(Wired(version: version, readAnswer: .init(id: id)))
        case .answer(let id, let text): return try frame(Wired(version: version, answer: .init(id: id, text: text)))
        case .listen: return try frame(Wired(version: version, listen: Nothing()))
        }
    }

    /// `versionMismatch` comes before anything else in the request is looked at.
    public static func readRequest(_ frame: Frame) -> Result<AgentRequest, AgentFailure> {
        guard frame.kind == .control, let version = try? JSONDecoder().decode(Version.self, from: frame.body) else {
            return .failure(AgentFailure(.invalidRequest))
        }
        guard version.version == protocolVersion else { return .failure(AgentFailure(.versionMismatch)) }
        if let told = try? JSONDecoder().decode(Told.self, from: frame.body).conversation {
            guard let id = UUID(exactly: told.id) else { return .failure(AgentFailure(.invalidRequest)) }
            return .success(.conversation(id: id, hasStarted: told.hasStarted))
        }
        if let wired = try? JSONDecoder().decode(Wired.self, from: frame.body), let request = wired.request { return .success(request) }
        guard let asked = try? JSONDecoder().decode(Asked.self, from: frame.body),
              asked.previousContext.cursor.map({ !$0.isEmpty && $0.utf8.count <= AgentRequest.maxCursor }) ?? true else {
            return .failure(AgentFailure(.invalidRequest))
        }
        return .success(.previousContext(cursor: asked.previousContext.cursor))
    }

    public static func encode(_ answer: AgentAnswer) throws -> Frame {
        switch answer {
        case .page(let text, let next, let wasCut): try frame(Answered(page: Page(text: text, next: next, wasCut: wasCut)))
        case .nothingEarlier: try frame(Answered(nothingEarlier: true))
        case .noted: try frame(Answered(noted: true))
        case .agents(let agents, let groups, let questions):
            try frame(Answered(agents: .init(connected: agents, groups: groups, questions: questions)))
        case .asked(let question): try frame(Answered(asked: question))
        case .askedAll(let questions): try frame(Answered(askedAll: questions))
        case .woken(let text): try frame(Answered(woken: text))
        case .refused(let reason, let agent): try frame(Answered(refused: Refused(reason: reason.rawValue, agent: agent)))
        }
    }

    /// `nil` for what is no answer. A reason that is not known here comes as `unavailable`.
    public static func readAnswer(_ frame: Frame) -> AgentAnswer? {
        guard frame.kind == .control, let answer = try? JSONDecoder().decode(Answered.self, from: frame.body) else { return nil }
        if let page = answer.page { return .page(text: page.text, next: page.next, wasCut: page.wasCut) }
        if let refused = answer.refused {
            return .refused(AgentRefusal(rawValue: refused.reason) ?? .unavailable, agent: refused.agent)
        }
        if answer.noted == true { return .noted }
        if let agents = answer.agents { return .agents(agents.connected, groups: agents.groups, questions: agents.questions) }
        if let asked = answer.asked { return .asked(asked) }
        if let asked = answer.askedAll { return .askedAll(asked) }
        if let text = answer.woken { return .woken(text) }
        return answer.nothingEarlier == true ? .nothingEarlier : nil
    }

    private struct Version: Decodable { var version: Int }
    private struct Position: Codable { var cursor: String? }
    private struct Asked: Codable {
        var version: Int
        var previousContext: Position
    }
    private struct Told: Codable {
        struct Conversation: Codable {
            var id: String
            var hasStarted: Bool
        }

        var version: Int
        var conversation: Conversation
    }

    private struct Nothing: Codable {}
    private struct Listening: Decodable { var listen: Nothing? }
    /// Only one of these in each request.
    private struct Wired: Codable {
        struct Words: Codable {
            var id: UUID?
            var to: AgentTag?
            var text: String?
        }

        var version: Int
        var connectedAgents: Nothing?
        var ask: Words?
        var readAnswer: Words?
        var answer: Words?
        var listen: Nothing?

        var request: AgentRequest? {
            if connectedAgents != nil { return .connectedAgents }
            if let text = ask?.text { return .ask(to: ask?.to, text: text) }
            if let id = readAnswer?.id { return .readAnswer(id) }
            if let id = answer?.id, let text = answer?.text { return .answer(id, text: text) }
            return listen == nil ? nil : .listen
        }
    }

    private struct Page: Codable {
        var text: String
        var next: String?
        var wasCut: Bool
    }
    private struct Refused: Codable {
        var reason: String
        var agent: Agent?
    }
    private struct Agents: Codable {
        var connected: [ConnectedAgent]
        var groups: [ConnectedGroup]
        var questions: [ReceivedQuestion]
    }
    private struct Answered: Codable {
        var page: Page?
        var nothingEarlier: Bool?
        var noted: Bool?
        var agents: Agents?
        var asked: AskedQuestion?
        var askedAll: [AskedQuestion]?
        var woken: String?
        var refused: Refused?
    }

    private static func frame(_ body: some Encodable) throws -> Frame {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Frame(kind: .control, body: try encoder.encode(body))
    }
}

extension UUID {
    /// Only the 36 characters of one, each in its place. `UUID(uuidString:)` also takes a space, a sign or `0x` for digits, and
    /// makes another id of them.
    public init?(exactly text: String) {
        let bytes = Array(text.utf8)
        guard bytes.count == 36 else { return nil }
        for (i, byte) in bytes.enumerated() {
            switch (i, byte) {
            case (8, 0x2D), (13, 0x2D), (18, 0x2D), (23, 0x2D): continue
            case (8, _), (13, _), (18, _), (23, _): return nil
            case (_, 0x30...0x39), (_, 0x41...0x46), (_, 0x61...0x66): continue
            default: return nil
            }
        }
        self.init(uuidString: text)
    }
}

/// A refusal that something throws.
public struct AgentFailure: Error, Equatable, Sendable {
    public let reason: AgentRefusal
    public let agent: Agent?

    public init(_ reason: AgentRefusal, agent: Agent? = nil) {
        self.reason = reason
        self.agent = agent
    }

    public var answer: AgentAnswer { .refused(reason, agent: agent) }
}
