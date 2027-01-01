import Foundation

public enum Request: Equatable, Sendable {
    /// `hello` and `shutdownService` never change format: they are what different versions still understand of each other.
    case hello(version: Int)
    case shutdownService
    case list
    /// As with `list`, including the states of terminals set aside. Replaces the previous exclusions.
    case listKeeping(projects: Set<UUID>, terminals: [UUID: Set<TerminalID>])
    case appearance(Palette)
    /// Answers `FolderInfo`.
    case inspect(folder: String)
    /// Repeating the same id returns the terminal that already exists. With an `expectedBranch`, opens only if the folder
    /// is still on it. The terminal stays in `project`, which nothing changes. `palette` is of a terminal with colors of its own, and
    /// `appearance` does not change it.
    case open(
        id: TerminalID, project: UUID, folder: String, expectedBranch: String?, worktree: WorktreeClaim? = nil, grid: Grid,
        palette: Palette? = nil
    )
    /// From here on the window gets the text of this terminal, starting with a snapshot. Answers the state of now.
    case attach(TerminalID)
    /// Ends `attach`. The terminal goes on. Does nothing to one that is not attached.
    case detach(TerminalID)
    case resize(TerminalID, Grid)
    case close(TerminalID, evenIfRunning: Bool)
    /// The answer is a `FolderReport`, and may take as long as the disk and Git do. Everything else goes on meanwhile.
    case inspectFolder(String, FolderCheck)
    /// The worktrees of the repository of this folder, as Git has them now. The answer is a `WorktreeReport`, and may take
    /// a few seconds. Everything else goes on meanwhile.
    case worktrees(folder: String)
    /// The branches of the repository of this folder. The answer is a `BranchReport`, and may take as long as `worktrees`.
    case branches(folder: String)
    case removeWorktreeAndBranch(removal: UUID, deletion: UUID)
    case undoBranchDeletion(ticket: UUID)
    case deleteBranch(ticket: UUID, allowUnintegrated: Bool)
    case inspectBranchDeletion(request: BranchDeletionRequest)
    case changeBranch(plan: BranchChangePlan, allowRunningProgram: Bool)
    case inspectBranchChange(plan: BranchChangePlan)
    case branchOverview(project: String)
    /// Whether this worktree can be made. Changes nothing. The answer is a `WorktreeCheck`.
    case checkWorktree(WorktreePlan)
    /// Checks everything again, and makes it. The answer is a `WorktreeOutcome`, and may take minutes. Everything else goes on
    /// meanwhile, also without the window, and one repository makes one at a time.
    case createWorktree(WorktreePlan)
    /// Compares committed changes of a worktree against a target branch. Read-only. Answers `WorktreeCompareReport`.
    case compareWorktree(WorktreeCompareRequest)
    /// Lightweight diff counts for a worktree against a target branch. Read-only. Answers `WorktreeDiffSummaryReport`.
    case worktreeDiffSummary(WorktreeCompareRequest)
    /// Available changes in the worktree of this branch, without a destination or a selection ticket.
    case countLocalFiles(project: String, branch: String)
    case inspectLocalFiles(WorktreePlan)
    case cancelLocalFiles(request: Int)
    case createWorktreeWithFiles(WorktreePlan, ticket: UUID, fileIDs: [UUID])
    /// Whether this worktree can be removed, and what would go with it. Changes nothing. The answer is a `RemovalReport`, and
    /// may take as long as looking at every file does. `projects` are the folders of every project of the window: only it
    /// knows them, and none of them goes with a worktree.
    case inspectRemoval(folder: String, worktree: WorktreeClaim, projects: [String])
    /// Looks at everything again, and takes the folder to the Trash only if it is still what `inspectRemoval` told. The branch
    /// stays. The answer is a `RemovalOutcome`, and everything else goes on meanwhile, as with `createWorktree`.
    case removeWorktree(ticket: UUID)
    /// The person was told of the `StrandedFolder` with this `id` and does not want to hear of it again, also from the next
    /// service. Does nothing to one that still waits where Nexo put it. Answers `Done` only when the disk has it no more.
    case dismissStranded(UUID)
    /// Checks everything again, and takes the branch of a worktree into another one when there is no conflict. When there is, it
    /// only tells the files. The answer is an `IntegrationOutcome`. One repository has one operation at a time. The window that
    /// leaves cancels it, but only before anything is written.
    case startIntegration(WorktreeIntegrationPlan)
    /// What is in a file in conflict. Read-only. Answers `ConflictReport`.
    case readConflict(ConflictQuery)
    /// The same as `startIntegration`, from the start, with a choice for each file in conflict.
    case finishIntegration(ResolvedIntegration)
    /// Saves, and then ends the shells, the chats and the service. Nothing ends if a program is running in a terminal that is not in
    /// `confirmed`, if a chat that is not in `chats` is working, or if saving fails. Without `saving`, the disk keeps what it
    /// already had. After `until`, in the `clock` of the service, nothing ends either: the person may have been told that it did
    /// not answer, and stayed.
    case quit(confirmed: [TerminalID], chats: [RunningChat.Identity] = [], saving: Bool = true, until: Int? = nil)
    /// Milliseconds that only mean something to this service. They go on while the Mac sleeps.
    case clock
    /// The Mac is shutting down, restarting or logging out: the same as `quit`, without asking about programs. A shell that
    /// has just exited may have been closed by the Mac, and comes back too.
    case systemExit
    /// A new shell for a terminal that only shows its text. `isChosen` when the person showed this very folder, and not only
    /// the one of the project: then what is in it does not have to be the worktree the terminal was opened in.
    case reopen(TerminalID, folder: String, isChosen: Bool = false)
    /// What the person said to the `HandoffQuestion` with this `id`. A yes is for that one time. Answers `Done`, or `tooLate`
    /// when the question was already settled, and then nothing goes out because of it.
    case answerHandoff(UUID, allow: Bool)
    /// What the person allowed between two terminals. With the `id` of one that is there, changes what is allowed in it. The
    /// service looks at everything again. Answers a `WireOutcome`.
    case connectWire(Wire)
    /// Cuts it at once, with all that waits in it, and ends nothing else. Answers a `WireCut`, also for one that is gone.
    case disconnectWire(UUID)
    /// Only of a question that still waits, in a wire or in a group. In a message to all, only for the ones that it still waits for.
    /// Answers `Done`, or `tooLate` when it already went to all.
    case cancelQuestion(UUID)
    /// The person wants the two agents to go on, and what waited goes, in its order. Answers `Done`, or `tooLate` when the wire is gone.
    case continueWire(UUID)
    /// What the person allowed among these terminals, all at once or nothing. A terminal without an agent may come too, and takes part
    /// after `joinGroup`. With the `id` of a group that is there, nothing changes and the answer is how it is. Answers a `GroupOutcome`.
    case formGroup(AgentGroup)
    /// The person allowed this one in the group: a new terminal, or the agent that is now in one that was already there. One that was
    /// connected from outside may come in, and the other way around. It gets nothing of what was said before. Answers a `GroupOutcome`.
    case joinGroup(UUID, GroupMember)
    /// Takes a terminal out at once, inside or outside, with what waits from it and for it. What was said stays in the group. Answers
    /// a `GroupLeaving`.
    case leaveGroup(UUID, TerminalID)
    /// Ends the group at once, with all that waits in it and with what was said. Answers a `WireCut`, also for one that is gone.
    case dissolveGroup(UUID)
    /// As `continueWire`, for a group.
    case continueGroup(UUID)
    /// Erases what was said in a group that ended. Answers `Done`, also when it was already gone.
    case eraseGroup(UUID)
    /// Of a chat. Each one goes with its own name, as `{"chatList":{}}`. Answers a `ChatReply`.
    case chat(ChatRequest)
}

/// Response to `hello`, with a frozen format.
public struct HelloResponse: Equatable, Sendable {
    public struct Summary: Equatable, Sendable {
        public var program: String?
        public var folder: String

        public init(program: String?, folder: String) {
            self.program = program
            self.folder = folder
        }
    }

    public var version: Int
    public var terminals: [Summary]

    public init(version: Int, terminals: [Summary]) {
        self.version = version
        self.terminals = terminals
    }
}

// Hand-written coding: the format must not depend on what the compiler generates.

struct Key: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ name: String) {
        stringValue = name
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        nil
    }
}

extension KeyedDecodingContainer<Key> {
    /// Of a value that is a name with its payload, as in `{"list":{}}`.
    func onlyName() throws -> String {
        guard allKeys.count == 1, let name = allKeys.first else { throw NexoError.unknownRequest }
        return name.stringValue
    }
}

extension Request: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = try container.onlyName()
        func payload() throws -> KeyedDecodingContainer<Key> {
            try container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
        }
        func id(_ payload: KeyedDecodingContainer<Key>) throws -> TerminalID {
            try payload.decode(TerminalID.self, forKey: Key("id"))
        }

        switch name {
        case "hello":
            self = .hello(version: try payload().decode(Int.self, forKey: Key("version")))
        case "shutdownService":
            self = .shutdownService
        case "list":
            self = .list
        case "listKeeping":
            let payload = try payload()
            self = .listKeeping(
                projects: try payload.decode(Set<UUID>.self, forKey: Key("projects")),
                terminals: try payload.decode([UUID: Set<TerminalID>].self, forKey: Key("terminals"))
            )
        case "appearance":
            self = .appearance(try payload().decode(Palette.self, forKey: Key("palette")))
        case "inspect":
            self = .inspect(folder: try payload().decode(String.self, forKey: Key("folder")))
        case "open":
            let payload = try payload()
            self = .open(
                id: try id(payload),
                project: try payload.decode(UUID.self, forKey: Key("project")),
                folder: try payload.decode(String.self, forKey: Key("folder")),
                expectedBranch: try payload.decodeIfPresent(String.self, forKey: Key("expectedBranch")),
                worktree: try payload.decodeIfPresent(WorktreeClaim.self, forKey: Key("worktree")),
                grid: try payload.decode(Grid.self, forKey: Key("grid")),
                palette: try payload.decodeIfPresent(Palette.self, forKey: Key("palette"))
            )
        case "attach":
            self = .attach(try id(payload()))
        case "detach":
            self = .detach(try id(payload()))
        case "resize":
            let payload = try payload()
            self = .resize(try id(payload), try payload.decode(Grid.self, forKey: Key("grid")))
        case "close":
            let payload = try payload()
            self = .close(
                try id(payload),
                evenIfRunning: try payload.decode(Bool.self, forKey: Key("evenIfRunning"))
            )
        case "inspectFolder":
            let payload = try payload()
            self = .inspectFolder(
                try payload.decode(String.self, forKey: Key("folder")),
                try payload.decode(FolderCheck.self, forKey: Key("check"))
            )
        case "branchOverview":
            let payload = try payload()
            self = .branchOverview(
                project: try payload.decode(String.self, forKey: Key("project"))
            )
        case "inspectBranchChange":
            let payload = try payload()
            self = .inspectBranchChange(
                plan: try payload.decode(BranchChangePlan.self, forKey: Key("plan"))
            )
        case "changeBranch":
            let payload = try payload()
            self = .changeBranch(
                plan: try payload.decode(BranchChangePlan.self, forKey: Key("plan")),
                allowRunningProgram: try payload.decode(Bool.self, forKey: Key("allowRunningProgram"))
            )
        case "inspectBranchDeletion":
            let payload = try payload()
            self = .inspectBranchDeletion(
                request: try payload.decode(BranchDeletionRequest.self, forKey: Key("request"))
            )
        case "deleteBranch":
            let payload = try payload()
            self = .deleteBranch(
                ticket: try payload.decode(UUID.self, forKey: Key("ticket")),
                allowUnintegrated: try payload.decode(Bool.self, forKey: Key("allowUnintegrated"))
            )
        case "undoBranchDeletion":
            let payload = try payload()
            self = .undoBranchDeletion(
                ticket: try payload.decode(UUID.self, forKey: Key("ticket"))
            )
        case "removeWorktreeAndBranch":
            let payload = try payload()
            self = .removeWorktreeAndBranch(
                removal: try payload.decode(UUID.self, forKey: Key("removal")),
                deletion: try payload.decode(UUID.self, forKey: Key("deletion"))
            )
        case "worktrees":
            self = .worktrees(folder: try payload().decode(String.self, forKey: Key("folder")))
        case "branches":
            self = .branches(folder: try payload().decode(String.self, forKey: Key("folder")))
        case "checkWorktree":
            self = .checkWorktree(try payload().decode(WorktreePlan.self, forKey: Key("plan")))
        case "createWorktree", "inspectLocalFiles", "createWorktreeWithFiles":
            let payload = try payload()
            let plan = try payload.decode(WorktreePlan.self, forKey: Key("plan"))
            if name == "createWorktreeWithFiles" {
                guard payload.allKeys.count == 3 else { throw NexoError.unknownRequest }
                self = .createWorktreeWithFiles(
                    plan, ticket: try payload.decode(UUID.self, forKey: Key("ticket")),
                    fileIDs: try payload.decode([UUID].self, forKey: Key("fileIDs"))
                )
            } else {
                guard payload.allKeys.count == 1 else { throw NexoError.unknownRequest }
                self = name == "createWorktree" ? .createWorktree(plan) : .inspectLocalFiles(plan)
            }
        case "countLocalFiles":
            let payload = try payload()
            guard payload.allKeys.count == 2 else { throw NexoError.unknownRequest }
            self = .countLocalFiles(
                project: try payload.decode(String.self, forKey: Key("project")),
                branch: try payload.decode(String.self, forKey: Key("branch"))
            )
        case "cancelLocalFiles":
            self = .cancelLocalFiles(request: try payload().decode(Int.self, forKey: Key("request")))
        case "compareWorktree":
            self = .compareWorktree(try payload().decode(WorktreeCompareRequest.self, forKey: Key("request")))
        case "worktreeDiffSummary":
            self = .worktreeDiffSummary(try payload().decode(WorktreeCompareRequest.self, forKey: Key("request")))
        case "inspectRemoval":
            let payload = try payload()
            self = .inspectRemoval(
                folder: try payload.decode(String.self, forKey: Key("folder")),
                worktree: try payload.decode(WorktreeClaim.self, forKey: Key("worktree")),
                projects: try payload.decode([String].self, forKey: Key("projects"))
            )
        case "removeWorktree":
            self = .removeWorktree(ticket: try payload().decode(UUID.self, forKey: Key("ticket")))
        case "dismissStranded":
            self = .dismissStranded(try payload().decode(UUID.self, forKey: Key("id")))
        case "startIntegration":
            self = .startIntegration(try payload().decode(WorktreeIntegrationPlan.self, forKey: Key("plan")))
        case "readConflict":
            self = .readConflict(try payload().decode(ConflictQuery.self, forKey: Key("query")))
        case "finishIntegration":
            self = .finishIntegration(try payload().decode(ResolvedIntegration.self, forKey: Key("resolved")))
        case "quit":
            let payload = try payload()
            self = .quit(
                confirmed: try payload.decode([TerminalID].self, forKey: Key("confirmed")),
                chats: try payload.decodeIfPresent([RunningChat.Identity].self, forKey: Key("chats")) ?? [],
                saving: try payload.decode(Bool.self, forKey: Key("saving")),
                until: try payload.decodeIfPresent(Int.self, forKey: Key("until"))
            )
        case "clock":
            self = .clock
        case "systemExit":
            self = .systemExit
        case "reopen":
            let payload = try payload()
            self = .reopen(
                try id(payload), folder: try payload.decode(String.self, forKey: Key("folder")),
                isChosen: try payload.decode(Bool.self, forKey: Key("isChosen"))
            )
        case "answerHandoff":
            let payload = try payload()
            self = .answerHandoff(
                try payload.decode(UUID.self, forKey: Key("id")), allow: try payload.decode(Bool.self, forKey: Key("allow"))
            )
        case "connectWire":
            self = .connectWire(try payload().decode(Wire.self, forKey: Key("wire")))
        case "disconnectWire":
            self = .disconnectWire(try payload().decode(UUID.self, forKey: Key("id")))
        case "cancelQuestion":
            self = .cancelQuestion(try payload().decode(UUID.self, forKey: Key("id")))
        case "continueWire":
            self = .continueWire(try payload().decode(UUID.self, forKey: Key("id")))
        case "formGroup":
            self = .formGroup(try payload().decode(AgentGroup.self, forKey: Key("group")))
        case "joinGroup":
            let payload = try payload()
            self = .joinGroup(
                try payload.decode(UUID.self, forKey: Key("id")), try payload.decode(GroupMember.self, forKey: Key("member"))
            )
        case "leaveGroup":
            let payload = try payload()
            self = .leaveGroup(
                try payload.decode(UUID.self, forKey: Key("id")), try payload.decode(TerminalID.self, forKey: Key("terminal"))
            )
        case "dissolveGroup":
            self = .dissolveGroup(try payload().decode(UUID.self, forKey: Key("id")))
        case "continueGroup":
            self = .continueGroup(try payload().decode(UUID.self, forKey: Key("id")))
        case "eraseGroup":
            self = .eraseGroup(try payload().decode(UUID.self, forKey: Key("id")))
        case _ where ChatRequest.names.contains(name):
            self = .chat(try ChatRequest(from: decoder))
        default:
            throw NexoError.unknownRequest
        }
    }

    public func encode(to encoder: any Encoder) throws {
        if case .chat(let request) = self { return try request.encode(to: encoder) }
        var container = encoder.container(keyedBy: Key.self)
        func payload(_ name: String) -> KeyedEncodingContainer<Key> {
            container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
        }

        switch self {
        case .hello(let version):
            var payload = payload("hello")
            try payload.encode(version, forKey: Key("version"))
        case .shutdownService:
            _ = payload("shutdownService")
        case .list:
            _ = payload("list")
        case .listKeeping(let projects, let terminals):
            var payload = payload("listKeeping")
            try payload.encode(projects, forKey: Key("projects"))
            try payload.encode(terminals, forKey: Key("terminals"))
        case .appearance(let palette):
            var payload = payload("appearance")
            try payload.encode(palette, forKey: Key("palette"))
        case .inspect(let folder):
            var payload = payload("inspect")
            try payload.encode(folder, forKey: Key("folder"))
        case .open(let id, let project, let folder, let expectedBranch, let worktree, let grid, let palette):
            var payload = payload("open")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(project, forKey: Key("project"))
            try payload.encode(folder, forKey: Key("folder"))
            try payload.encodeIfPresent(expectedBranch, forKey: Key("expectedBranch"))
            try payload.encodeIfPresent(worktree, forKey: Key("worktree"))
            try payload.encode(grid, forKey: Key("grid"))
            try payload.encodeIfPresent(palette, forKey: Key("palette"))
        case .attach(let id):
            var payload = payload("attach")
            try payload.encode(id, forKey: Key("id"))
        case .detach(let id):
            var payload = payload("detach")
            try payload.encode(id, forKey: Key("id"))
        case .resize(let id, let grid):
            var payload = payload("resize")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(grid, forKey: Key("grid"))
        case .close(let id, let evenIfRunning):
            var payload = payload("close")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(evenIfRunning, forKey: Key("evenIfRunning"))
        case .inspectFolder(let folder, let check):
            var payload = payload("inspectFolder")
            try payload.encode(folder, forKey: Key("folder"))
            try payload.encode(check, forKey: Key("check"))
        case .branchOverview(let project):
            var payload = payload("branchOverview")
            try payload.encode(project, forKey: Key("project"))
        case .inspectBranchChange(let plan):
            var payload = payload("inspectBranchChange")
            try payload.encode(plan, forKey: Key("plan"))
        case .changeBranch(let plan, let allowRunningProgram):
            var payload = payload("changeBranch")
            try payload.encode(plan, forKey: Key("plan"))
            try payload.encode(allowRunningProgram, forKey: Key("allowRunningProgram"))
        case .inspectBranchDeletion(let request):
            var payload = payload("inspectBranchDeletion")
            try payload.encode(request, forKey: Key("request"))
        case .deleteBranch(let ticket, let allowUnintegrated):
            var payload = payload("deleteBranch")
            try payload.encode(ticket, forKey: Key("ticket"))
            try payload.encode(allowUnintegrated, forKey: Key("allowUnintegrated"))
        case .undoBranchDeletion(let ticket):
            var payload = payload("undoBranchDeletion")
            try payload.encode(ticket, forKey: Key("ticket"))
        case .removeWorktreeAndBranch(let removal, let deletion):
            var payload = payload("removeWorktreeAndBranch")
            try payload.encode(removal, forKey: Key("removal"))
            try payload.encode(deletion, forKey: Key("deletion"))
        case .worktrees(let folder):
            var payload = payload("worktrees")
            try payload.encode(folder, forKey: Key("folder"))
        case .branches(let folder):
            var payload = payload("branches")
            try payload.encode(folder, forKey: Key("folder"))
        case .checkWorktree(let plan):
            var payload = payload("checkWorktree")
            try payload.encode(plan, forKey: Key("plan"))
        case .createWorktree(let plan):
            var payload = payload("createWorktree")
            try payload.encode(plan, forKey: Key("plan"))
        case .compareWorktree(let request):
            var payload = payload("compareWorktree")
            try payload.encode(request, forKey: Key("request"))
        case .worktreeDiffSummary(let request):
            var payload = payload("worktreeDiffSummary")
            try payload.encode(request, forKey: Key("request"))
        case .countLocalFiles(let project, let branch):
            var payload = payload("countLocalFiles")
            try payload.encode(project, forKey: Key("project"))
            try payload.encode(branch, forKey: Key("branch"))
        case .inspectLocalFiles(let plan):
            var payload = payload("inspectLocalFiles")
            try payload.encode(plan, forKey: Key("plan"))
        case .cancelLocalFiles(let number):
            var payload = payload("cancelLocalFiles")
            try payload.encode(number, forKey: Key("request"))
        case .createWorktreeWithFiles(let plan, let ticket, let fileIDs):
            var payload = payload("createWorktreeWithFiles")
            try payload.encode(plan, forKey: Key("plan"))
            try payload.encode(ticket, forKey: Key("ticket"))
            try payload.encode(fileIDs, forKey: Key("fileIDs"))
        case .inspectRemoval(let folder, let worktree, let projects):
            var payload = payload("inspectRemoval")
            try payload.encode(folder, forKey: Key("folder"))
            try payload.encode(worktree, forKey: Key("worktree"))
            try payload.encode(projects, forKey: Key("projects"))
        case .removeWorktree(let ticket):
            var payload = payload("removeWorktree")
            try payload.encode(ticket, forKey: Key("ticket"))
        case .dismissStranded(let id):
            var payload = payload("dismissStranded")
            try payload.encode(id, forKey: Key("id"))
        case .startIntegration(let plan):
            var payload = payload("startIntegration")
            try payload.encode(plan, forKey: Key("plan"))
        case .readConflict(let query):
            var payload = payload("readConflict")
            try payload.encode(query, forKey: Key("query"))
        case .finishIntegration(let resolved):
            var payload = payload("finishIntegration")
            try payload.encode(resolved, forKey: Key("resolved"))
        case .quit(let confirmed, let chats, let saving, let until):
            var payload = payload("quit")
            try payload.encode(confirmed, forKey: Key("confirmed"))
            if !chats.isEmpty { try payload.encode(chats, forKey: Key("chats")) }
            try payload.encode(saving, forKey: Key("saving"))
            try payload.encodeIfPresent(until, forKey: Key("until"))
        case .clock:
            _ = payload("clock")
        case .systemExit:
            _ = payload("systemExit")
        case .reopen(let id, let folder, let isChosen):
            var payload = payload("reopen")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(folder, forKey: Key("folder"))
            try payload.encode(isChosen, forKey: Key("isChosen"))
        case .answerHandoff(let id, let allow):
            var payload = payload("answerHandoff")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(allow, forKey: Key("allow"))
        case .connectWire(let wire):
            var payload = payload("connectWire")
            try payload.encode(wire, forKey: Key("wire"))
        case .disconnectWire(let id):
            var payload = payload("disconnectWire")
            try payload.encode(id, forKey: Key("id"))
        case .cancelQuestion(let id):
            var payload = payload("cancelQuestion")
            try payload.encode(id, forKey: Key("id"))
        case .continueWire(let id):
            var payload = payload("continueWire")
            try payload.encode(id, forKey: Key("id"))
        case .formGroup(let group):
            var payload = payload("formGroup")
            try payload.encode(group, forKey: Key("group"))
        case .joinGroup(let id, let member):
            var payload = payload("joinGroup")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(member, forKey: Key("member"))
        case .leaveGroup(let id, let terminal):
            var payload = payload("leaveGroup")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(terminal, forKey: Key("terminal"))
        case .dissolveGroup(let id):
            var payload = payload("dissolveGroup")
            try payload.encode(id, forKey: Key("id"))
        case .continueGroup(let id):
            var payload = payload("continueGroup")
            try payload.encode(id, forKey: Key("id"))
        case .eraseGroup(let id):
            var payload = payload("eraseGroup")
            try payload.encode(id, forKey: Key("id"))
        case .chat: break
        }
    }
}

extension HelloResponse: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        version = try container.decode(Int.self, forKey: Key("version"))
        var list = try container.nestedUnkeyedContainer(forKey: Key("terminals"))
        terminals = []
        while !list.isAtEnd {
            let item = try list.nestedContainer(keyedBy: Key.self)
            terminals.append(Summary(
                program: try item.decodeIfPresent(String.self, forKey: Key("program")),
                folder: try item.decode(String.self, forKey: Key("folder"))
            ))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(version, forKey: Key("version"))
        var list = container.nestedUnkeyedContainer(forKey: Key("terminals"))
        for terminal in terminals {
            var item = list.nestedContainer(keyedBy: Key.self)
            try item.encodeIfPresent(terminal.program, forKey: Key("program"))
            try item.encode(terminal.folder, forKey: Key("folder"))
        }
    }
}
