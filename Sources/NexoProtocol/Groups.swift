import Foundation

/// A terminal of a group, with the agent that the person saw in it. What is in the group is the terminal, and the agent in it may change.
public struct GroupMember: Codable, Hashable, Sendable {
    public var terminal: TerminalID
    /// `nil` when there was only the shell.
    public var agent: Agent?
    /// It asks the group, and nobody asks it. It is not one of the terminals that the group counts.
    public var isOutside: Bool

    public init(terminal: TerminalID, agent: Agent?, isOutside: Bool = false) {
        self.terminal = terminal
        self.agent = agent
        self.isOutside = isOutside
    }
}

/// What the person allows when they make a group: each agent in it may ask any of the others, or all of them, and one from outside
/// may ask those. It is for the agents that are there now, and whoever comes after them has nothing of it.
///
/// The window makes the `id`, as for a wire, and keeps it with the layout.
public struct AgentGroup: Codable, Equatable, Sendable {
    /// Terminals in a group. As many others may be connected from outside.
    public static let maxMembers = 8
    /// Groups in a project.
    public static let maxGroups = 16
    /// Characters in a name. The service takes controls out, and keeps the start of a longer one.
    public static let longestName = 100

    public var id: UUID
    public var name: String
    public var members: [GroupMember]

    public init(id: UUID, name: String, members: [GroupMember]) {
        self.id = id
        self.name = name
        self.members = members
    }
}

/// A terminal of a group as it is now. This is all that its row in the panel needs, and it comes again when any of it changes.
public struct LiveMember: Codable, Equatable, Sendable {
    public var terminal: TerminalID
    public var isOutside: Bool
    /// The one that is there now, allowed or not. `nil` when there is only the shell.
    public var agent: Agent?
    public var role: WireRole
    /// Whether the person allowed the very agent that is there now. False for another one, for the same one opened again, and for one
    /// that cannot take part yet. Until they allow it with `joinGroup`, nothing goes from it or to it.
    public var isAllowed: Bool

    public init(terminal: TerminalID, isOutside: Bool = false, agent: Agent?, role: WireRole, isAllowed: Bool) {
        self.terminal = terminal
        self.isOutside = isOutside
        self.agent = agent
        self.role = role
        self.isAllowed = isAllowed
    }

    public var mayAsk: Bool { isAllowed && (role == .asksAndAnswers || role == .onlyAsks) }
    /// Also whether it gets the messages to all.
    public var mayBeAsked: Bool { isAllowed && role == .asksAndAnswers && !isOutside }
    /// There is something for the person to confirm. The others wait for an agent, or for a Codex opened with `nexo codex`.
    public var needsConfirmation: Bool { !isAllowed && (role == .asksAndAnswers || role == .onlyAsks) }
}

/// A group as it is now. The service has it for as long as at least two terminals are in it, also when only one of them can be asked.
/// One that the window has and that the service does not tell of is not active: nothing goes by until the person forms it again.
public struct LiveGroup: Codable, Equatable, Sendable {
    public var id: UUID
    public var project: UUID
    public var name: String
    /// In the order they came. The ones from outside are here too.
    public var members: [LiveMember]
    /// Too many messages went by without the person, in the whole group. What is asked waits until they send something in one of its
    /// terminals, or say so. An answer still goes by.
    public var isPaused: Bool

    public init(id: UUID, project: UUID, name: String, members: [LiveMember], isPaused: Bool = false) {
        self.id = id
        self.project = project
        self.name = name
        self.members = members
        self.isPaused = isPaused
    }
}

/// Why nothing changed. Nothing was sent.
public enum GroupDenial: Codable, Equatable, Sendable {
    /// Something about one terminal: `sameTerminal` when it comes twice, `unknownTerminal`, `otherProject`, `agentChanged`, or
    /// `cannotReceive` for an agent that only asks and was to come inside a group that is there. One that is already inside stays, and
    /// then only asks, also when the person confirms the whole group again.
    case terminal(TerminalID, WireDenial)
    /// This terminal is already inside another group. It may still ask this one from outside.
    case inOtherGroup(TerminalID, group: UUID)
    /// Making a group takes two agents that can be asked.
    case tooFew
    /// The group has all the terminals that it may have.
    case full
    /// The project has all the groups that it may have.
    case tooMany
    /// The group is not there anymore.
    case gone
}

public enum GroupOutcome: Codable, Equatable, Sendable {
    case done(LiveGroup)
    case refused(GroupDenial)
}

/// What came of taking a terminal out of a group.
public enum GroupLeaving: Codable, Equatable, Sendable {
    /// Also when it was not there.
    case left(WireCut)
    /// Only one terminal would be left. Nothing changed: the person has to say that the group ends, and then it is `dissolveGroup`.
    case wouldEnd
}

/// Why a group is not there anymore. Its terminals go on.
public enum GroupEnding: String, Codable, CaseIterable, Sendable {
    /// By the person. Its conversation is gone too.
    case dissolved
    /// Only one terminal was left. Its conversation is kept, in memory, until the person erases it or the service ends.
    case terminalClosed
}

public struct EndedGroup: Codable, Equatable, Sendable {
    public var id: UUID
    public var project: UUID
    public var name: String
    public var reason: GroupEnding
    public var endedAt: Date
    /// Something was said, and it can still be read. Without it there is nothing to open.
    public var hasConversation: Bool

    public init(id: UUID, project: UUID, name: String, reason: GroupEnding, endedAt: Date, hasConversation: Bool) {
        self.id = id
        self.project = project
        self.name = name
        self.reason = reason
        self.endedAt = endedAt
        self.hasConversation = hasConversation
    }
}

/// Who asked or was asked, as it was then. The conversation is read after the terminal closed, or has another agent.
public struct GroupSpeaker: Codable, Hashable, Sendable {
    public var terminal: TerminalID
    public var agent: Agent
    /// Only the name of the folder.
    public var folder: String
    public var branch: String?

    public init(terminal: TerminalID, agent: Agent, folder: String, branch: String?) {
        self.terminal = terminal
        self.agent = agent
        self.folder = folder
        self.branch = branch
    }
}

/// What came of a question in one of the terminals that it is for.
public struct GroupReceipt: Codable, Equatable, Sendable {
    public var to: GroupSpeaker
    /// When it went, also for one that may not have arrived.
    public var deliveredAt: Date?
    /// The same as in a wire. Each one goes on by itself: one that fails does not stop the others.
    public var state: AgentQuestion.State
    /// The person cut it before who asked got the answer, which then only the person can read. For good, also when both are together
    /// again. Only with an answer, and `nil` means false.
    public var isWithheld: Bool?

    public init(to: GroupSpeaker, deliveredAt: Date? = nil, state: AgentQuestion.State = .waiting(.busy), isWithheld: Bool? = nil) {
        self.to = to
        self.deliveredAt = deliveredAt
        self.state = state
        self.isWithheld = isWithheld
    }
}

/// One question in a group, to one of the others or to all of them. Only in memory. The ones of a terminal connected from outside are
/// here too, and are the ones where it is in `from`.
public struct GroupQuestion: Codable, Equatable, Sendable {
    public var id: UUID
    public var group: UUID
    /// Of all the ones of the group. The first one is 1.
    public var number: Int
    public var from: GroupSpeaker
    public var text: String
    public var askedAt: Date
    /// It was for whoever could be asked then. Also true when that was only one.
    public var isToAll: Bool
    /// At least one, each terminal once, and always the same ones.
    public var receipts: [GroupReceipt]

    public init(
        id: UUID, group: UUID, number: Int, from: GroupSpeaker, text: String, askedAt: Date, isToAll: Bool, receipts: [GroupReceipt]
    ) {
        self.id = id
        self.group = group
        self.number = number
        self.from = from
        self.text = text
        self.askedAt = askedAt
        self.isToAll = isToAll
        self.receipts = receipts
    }

    /// Whether there is still something to cancel.
    public var isWaiting: Bool { receipts.contains { if case .waiting = $0.state { true } else { false } } }
}
