import Foundation

/// Goes up with every change in service behavior. Without it, a new window would talk to an old service still alive.
/// The cost: a new window cannot reach the terminals of that old service, and can only offer to end it.
///
/// 3: `resize` wraps the line of the cursor instead of cutting it, so enlarging a terminal and going back keeps its text.
/// 4: the agent and the branch of each terminal, `inspect`, `expectedBranch` in `open`, and grids down to 2 × 1.
/// 5: widening a terminal with wide characters no longer ends the service.
/// 6: a new width leaves the cursor and the saved position on the same character, and the snapshot also has the
/// saved position.
/// 7: the service saves the terminals and brings them back, and `list` tells how that went.
/// 8: each terminal belongs to a project, `detach`, `inspectFolder`, and every window is told what changes in every
/// terminal.
/// 9: window and service answer only to each other's build, and `SIGUSR1` is how a window of another one ends the service.
/// The state of a terminal has `hidesInput`, and `textRemoval` tells of the text of a closed terminal still on the disk.
/// 10: a session that cannot be read now stays on the disk as it is, and comes back in the next service that can read it.
/// 11: `inspectFolder` tells of the folder even when Git takes too long, with Git as not checked, unless the window waits
/// for Git. What it says of Git and of a branch always comes from a reading that started after the request.
/// 12: the text of the last session, and its mark, stay above a new shell that clears the screen while it opens.
/// 13: `worktrees`, with what tells each one from the others and how much of the list there is. `open` takes the worktree the
/// folder has to be, and `inspect` tells a folder outside Git from one that could not be read.
/// 15: `close`, `quit` and the `hello` of another version also tell of a program in the background or suspended. The state of
/// a terminal still has only the one in the foreground.
/// 16: a terminal opened in a worktree gets no new shell while another one is in its folder, unless `reopen` says that the
/// person chose it.
/// 17: `branches`, `checkWorktree` and `createWorktree`. A list of worktrees tells the ones that are not whole yet.
/// 18: `compareWorktree` and `worktreeDiffSummary`, read-only commit comparison between a worktree and its target branch.
/// 19: `inspectRemoval`, `removeWorktree` and `dismissStranded`, and `list` tells of a worktree whose folder could not go back to
/// its place.
/// 21: `startIntegration`, which takes the branch of a worktree into another one when there is no conflict.
/// 22: `startIntegration` tells which files are in conflict, `readConflict` what is in each one, and `finishIntegration` ends it
/// with what the person chose.
/// 23: `inspectLocalFiles`, `cancelLocalFiles` and `createWorktreeWithFiles`, to inspect and select local changes for a new worktree.
/// 24: a worktree whose folder could not go back to its place tells when it may be in the Trash.
/// 25: `countLocalFiles` reads only the source branch, and the list also tells which folder it read.
/// 26: the service locks and checks the version of the data before opening them, and does not start on data of a newer version.
/// 27: `listKeeping` lists saved terminals without restoring their text or starting their shells. Live jobs keep running.
/// 28: agents have a socket of their own, `handoffAsked` and `handoffSettled` tell of what one of them waits for,
/// `answerHandoff` is what the person says to it, and `handoffRefused` tells of what could not even be asked.
/// `nexo codex` links a Codex to its terminal through that same socket, and `codex` tells of one that is not linked.
/// 29: `connectWire`, `disconnectWire`, `cancelQuestion` and `continueWire` are of a wire between two terminals. `wire`, `wireEnded`
/// and `wireQuestion` tell of it and of what goes by, and `TerminalState` has `wireRole`. In the socket of the agents there is how to ask, to answer and to be asked.
/// 30: `formGroup`, `joinGroup`, `leaveGroup`, `dissolveGroup`, `continueGroup` and `eraseGroup` are of a group of terminals, and
/// `group`, `groupEnded`, `groupErased` and `groupQuestion` tell of it. `cancelQuestion` is also of a question in a group.
/// 31: `open` tells the colors of a terminal that does not follow the theme, and `TerminalState` may say that OpenCode is in front.
/// 32: local branch overview, checkout, deletion and undo. Worktree comparison and integration accept an unattached source.
/// 33: `chatList`, `chatOpen`, `chatAttach`, `chatPage`, `chatDetach`, `chatSaveDraft`, `chatSend`, `chatInterrupt`, `chatResume`,
/// `chatPermissionReply`, `chatSelect`, `chatCatalog`, `chatAccounts`, `chatAttachFile` and `chatRename` are of chats that the service
/// keeps, and `chatUpdate` tells of one that the window is attached to.
/// 34: `chatArchive` and `chatDelete`. `quit` tells of the chats that are working, and takes the ones the person saw. A worktree with
/// one of them is not removed.
/// 35: `chatContext`, `chatCompact`, `chatSetAutoCompact` and `chatCancelWaiting`. The state of a chat and `chatUpdate` tell how much of
/// the window of the model is in use and of its compactions, and `chatSend` may answer that the message waits for one.
/// 36: `chatAccountUsage`, `chatSkills` and `chatMCPSettings`. `chatAccounts` takes `setUsageReading`, an account tells `readsUsage`, and
/// the capabilities of a chat tell of these, of its MCP servers and of artifacts.
public let protocolVersion = 36

/// From this one on, the service tells a window of another build nothing about its terminals.
public let firstVersionCheckingPeers = 9

/// The services before this one keep no text, and what is open in them does not come back.
public let firstVersionKeepingText = 7

/// The only project there was before the terminals had one: those saved without a project belong to it.
public let firstProject = UUID(uuidString: "6E65786F-0000-4000-8000-000000000001")!

/// Lines kept above the screen of each terminal, in the service and in the window.
public let historyLines = 5000

public struct TerminalID: Hashable, Codable, Sendable {
    public let value: UUID

    public init(_ value: UUID = UUID()) {
        self.value = value
    }

    public init(from decoder: any Decoder) throws {
        value = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

public struct Grid: Codable, Equatable, Sendable {
    public var columns: Int
    public var rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
    }

    /// What the engine can take. The smallest size of a frame is up to the window.
    public static let columnLimits = 2...500
    public static let rowLimits = 1...300

    public var isValid: Bool {
        Self.columnLimits.contains(columns) && Self.rowLimits.contains(rows)
    }
}

public struct ColorValue: Codable, Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    /// `ColorValue(0x202124)`
    public init(_ hex: UInt32) {
        self.init(
            r: UInt8(truncatingIfNeeded: hex >> 16),
            g: UInt8(truncatingIfNeeded: hex >> 8),
            b: UInt8(truncatingIfNeeded: hex)
        )
    }
}

public struct Palette: Codable, Equatable, Sendable {
    public static let ansiColorCount = 16

    public var text: ColorValue
    public var background: ColorValue
    public var cursor: ColorValue
    public var ansi: [ColorValue]

    public init(text: ColorValue, background: ColorValue, cursor: ColorValue, ansi: [ColorValue]) {
        self.text = text
        self.background = background
        self.cursor = cursor
        self.ansi = ansi
    }

    public var isValid: Bool {
        ansi.count == Self.ansiColorCount
    }
}

/// Without a shell, a terminal that came back from the disk only shows the text it had.
public enum Situation: String, Codable, Sendable {
    case live, folderMissing, shellFailed
}

/// The agents Nexo recognizes. Only information: being recognized gives no permission.
public enum Agent: String, Codable, Sendable {
    case claudeCode, codex, antigravity, openCode

    /// Whether it goes on with the work of another one, and talks to the others through wires and groups. Of one that does not, Nexo
    /// only shows that it is there.
    public var connects: Bool { self != .openCode }

    public var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .openCode: "OpenCode"
        }
    }
}

public struct TerminalState: Codable, Equatable, Sendable {
    public var id: TerminalID
    /// The one it was opened in. Nothing changes it.
    public var project: UUID
    /// Zero without a shell.
    public var pid: Int32
    public var folder: String
    /// Of `folder`, never of the one before it: `nil` outside Git and until it is read. With a detached HEAD, the start of
    /// the commit.
    public var branch: String?
    /// "zsh". Shown in the frame header when no agent is in use.
    public var shell: String
    public var agent: Agent?
    /// `nil` when only the shell is in use; empty when there is a program without a readable name, or no way to tell.
    /// With an agent, its display name. Only the one in the foreground, and never for the header.
    public var program: String?
    public var grid: Grid
    public var situation: Situation
    /// The program is reading a line without showing it, as a password. Never what is typed.
    public var hidesInput: Bool
    public var wireRole: WireRole

    public init(
        id: TerminalID, project: UUID, pid: Int32, folder: String, branch: String?, shell: String, agent: Agent?,
        program: String?, grid: Grid, situation: Situation = .live, hidesInput: Bool = false,
        wireRole: WireRole = .noAgent
    ) {
        self.id = id
        self.project = project
        self.pid = pid
        self.folder = folder
        self.branch = branch
        self.shell = shell
        self.agent = agent
        self.program = program
        self.grid = grid
        self.situation = situation
        self.hidesInput = hidesInput
        self.wireRole = wireRole
    }

    /// The one that wires and groups may count on.
    public var connectedAgent: Agent? { agent.flatMap { $0.connects ? $0 : nil } }
}

/// Response to `list`: the open terminals, and how those of the last session came back from the disk.
public struct Session: Codable, Equatable, Sendable {
    public enum Previous: String, Codable, Sendable {
        case ok
        case unreadable
        /// Written by a newer Nexo. The service saves nothing over it, and the window must not save the layout either.
        case newerVersion
    }

    public var terminals: [TerminalState]
    public var previous: Previous
    /// How many did not come back because their record was damaged.
    public var lost: Int
    /// Told in every list, until each one is back in its place or the person dismisses it.
    public var stranded: [StrandedFolder]

    public init(terminals: [TerminalState], previous: Previous = .ok, lost: Int = 0, stranded: [StrandedFolder] = []) {
        self.terminals = terminals
        self.previous = previous
        self.lost = lost
        self.stranded = stranded
    }
}

public struct RunningProgram: Codable, Equatable, Sendable {
    public var id: TerminalID
    /// `nil` when the system does not report the name.
    public var program: String?
    public var folder: String

    public init(id: TerminalID, program: String?, folder: String) {
        self.id = id
        self.program = program
        self.folder = folder
    }
}

/// A chat whose CLI is working, waits for the person or still has a subagent. Apart from the terminals: no id here is of one.
public struct RunningChat: Codable, Equatable, Sendable {
    public enum Activity: String, Codable, Sendable {
        /// Also while it compacts.
        case working
        /// It asked something, and goes on only after the answer.
        case waiting
        /// The answer is over, and some subagent is not.
        case subagents
    }

    /// What the person saw when it was asked about. Another turn, or another life of the service, was not seen.
    public struct Identity: Codable, Hashable, Sendable {
        public var chat: ChatDTO.Reference
        public var instance: UUID
        /// Or the compaction, between turns.
        public var turn: UUID?

        public init(chat: ChatDTO.Reference, instance: UUID, turn: UUID?) {
            self.chat = chat
            self.instance = instance
            self.turn = turn
        }
    }

    public var identity: Identity
    public var provider: ChatDTO.Provider
    public var title: String
    public var folder: String
    public var activity: Activity

    public init(identity: Identity, provider: ChatDTO.Provider, title: String, folder: String, activity: Activity) {
        self.identity = identity
        self.provider = provider
        self.title = title
        self.folder = folder
        self.activity = activity
    }
}

public enum QuitResult: Equatable, Sendable {
    case ended
    /// One program for each terminal with any, also in the background or suspended, and every chat that is not over. Nothing was
    /// ended.
    case busy([RunningProgram], chats: [RunningChat] = [])
}

/// As the services before the chats write it, which the window also reads.
extension QuitResult: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = try container.onlyName()
        switch name {
        case "ended": self = .ended
        case "busy":
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
            self = .busy(
                try payload.decode([RunningProgram].self, forKey: Key("_0")),
                chats: try payload.decodeIfPresent([RunningChat].self, forKey: Key("chats")) ?? []
            )
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .ended: _ = container.nestedContainer(keyedBy: Key.self, forKey: Key("ended"))
        case .busy(let programs, let chats):
            var payload = container.nestedContainer(keyedBy: Key.self, forKey: Key("busy"))
            try payload.encode(programs, forKey: Key("_0"))
            if !chats.isEmpty { try payload.encode(chats, forKey: Key("chats")) }
        }
    }
}

/// Response to `inspect`.
public struct FolderInfo: Codable, Equatable, Sendable {
    public var branch: String?
    /// `nil` when nobody could tell: the disk refused or took too long.
    public var usesGit: Bool?

    public init(branch: String?, usesGit: Bool? = nil) {
        self.branch = branch
        self.usesGit = branch == nil ? usesGit : true
    }
}

/// The service closes a busy terminal only when the window confirms.
public enum CloseResult: Codable, Equatable, Sendable {
    case closed
    case busy(program: String?, folder: String)
}

/// Sent to every window, whether it shows the terminal or not.
public enum Event: Codable, Equatable, Sendable {
    case changed(TerminalState)
    case ended(TerminalID)
    /// The list or some text could not be saved, or everything is saved again. Goes to every window.
    case storage(saved: Bool)
    /// The text of a closed terminal could not be deleted, once for each terminal, or none is left. Goes to every window.
    case textRemoval(done: Bool)
    /// A window of another build asked the service to end, and something is open that it had not seen, or that cannot be told
    /// apart. Nothing ended. Goes only to windows of another build, and does not say what is open.
    case replacementRefused
    /// An agent waits for the person. Goes to every window, and again to one that asks for the list while it is open.
    case handoffAsked(HandoffQuestion)
    /// Nobody waits for the answer to this question anymore: it was given, or the agent or its terminal is gone.
    case handoffSettled(UUID)
    /// Nothing went to an agent, and nobody was asked. Goes to every window, and not again for each time the agent insists.
    case handoffRefused(HandoffRefusal)
    /// Goes to every window that has the list.
    case codex(CodexNotice)
    /// A wire is there, or changed. This one and the next two go to every window that has the list, and again to one that asks for it.
    case wire(LiveWire)
    case wireEnded(UUID, WireEnding)
    case wireQuestion(AgentQuestion)
    /// A group is there, or changed. This one and the next three go to the same windows as the ones of a wire.
    case group(LiveGroup)
    /// To a window that asks for the list, only for as long as there is a conversation to read, and the questions come after it.
    case groupEnded(EndedGroup)
    /// The conversation of a group that ended is not there anymore: the person erased it, or newer ones took its place.
    case groupErased(UUID)
    /// One is there, or changed. Always whole, with all its receipts. The oldest ones that are over leave without a word when there are
    /// too many.
    case groupQuestion(GroupQuestion)
    /// Only to the windows attached to this chat, in the order of its revisions.
    case chatUpdate(ChatDTO.Update)
}

/// Errors travel only as codes: they never carry a path, terminal text or an argument.
public enum NexoError: String, Error, Codable, Sendable {
    case unknownRequest
    case versionMismatch
    case invalidGrid
    case invalidPalette
    case invalidFolder
    /// The folder is not on the branch the person saw. Nothing was opened.
    case destinationChanged
    case shellFailedToOpen
    case unknownTerminal
    case invalidFrame
    case invalidResponse
    case channelClosed
    case serviceUnavailable
    case storageFailed
    /// The same, of a conversation. The terminals have nothing to do with it.
    case chatNotSaved
    /// The request was only good until a moment that has passed, and nothing was done.
    case tooLate
}
