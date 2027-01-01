import Foundation
@testable import NexoProtocol
import Testing

@Suite struct ProtocolTests {
    static let black = ColorValue(0x000000)
    static let palette = Palette(text: ColorValue(0x202124), background: ColorValue(0xFFFFFF), cursor: ColorValue(0x202124), ansi: Array(repeating: black, count: 16))

    // MARK: Frozen format

    private func bytes(_ json: String) -> Data {
        withUnsafeBytes(of: UInt32(json.utf8.count).bigEndian) { Data($0) } + [1] + Data(json.utf8)
    }

    @Test func `the bytes of hello, its response and shutdownService do not change`() throws {
        #expect(protocolVersion == 35 && firstVersionCheckingPeers == 9)
        #expect(try Message.encode(.hello(version: 1), n: 1).encoded
            == bytes(#"{"body":{"hello":{"version":1}},"n":1}"#))
        #expect(try Message.encode(.shutdownService, n: 2).encoded
            == bytes(#"{"body":{"shutdownService":{}},"n":2}"#))
        let response = HelloResponse(version: 4, terminals: [
            .init(program: "claude", folder: "/tmp/api"), .init(program: nil, folder: "/tmp"),
        ])
        #expect(try Message.encode(.success(response), n: 1).encoded == bytes(
            #"{"body":{"ok":{"terminals":[{"folder":"/tmp/api","program":"claude"},{"folder":"/tmp"}],"version":4}},"n":1}"#
        ))
    }

    /// They go to a window of another build.
    @Test func `the bytes of what says why a service did not end do not change`() throws {
        #expect(try Message.encode(.replacementRefused).encoded
            == bytes(#"{"body":{"event":{"replacementRefused":{}}},"n":0}"#))
        #expect(try Message.encode(.storage(saved: false)).encoded
            == bytes(#"{"body":{"event":{"storage":{"saved":false}}},"n":0}"#))
    }

    @Test func `every request comes back equal after encoding`() throws {
        let id = TerminalID()
        let conflictPlan = WorktreeIntegrationPlan(
            project: "/tmp/a", sourcePath: "/wt/filtros", sourceBranch: "feat/filtros", targetBranch: "main",
            expectedSourceCommit: String(repeating: "0a", count: 20), expectedTargetCommit: String(repeating: "0b", count: 20)
        )
        let requests: [Request] = [
            .hello(version: 1), .shutdownService, .list, .appearance(Self.palette),
            .listKeeping(projects: [UUID()], terminals: [UUID(): [id]]),
            .inspect(folder: "/tmp/naïve folder"),
            .open(id: id, project: UUID(), folder: "/tmp/naïve folder", expectedBranch: nil, grid: Grid(columns: 62, rows: 13)),
            .open(id: id, project: UUID(), folder: "/tmp", expectedBranch: "fix/\"a b\"", grid: Grid(columns: 2, rows: 1)),
            .open(
                id: id, project: UUID(), folder: "/wt/a", expectedBranch: "a",
                worktree: WorktreeClaim(project: "/tmp/naïve folder", identity: "a@1.2"), grid: Grid(columns: 2, rows: 1)
            ),
            .open(
                id: id, project: UUID(), folder: "/tmp", expectedBranch: nil, grid: Grid(columns: 2, rows: 1), palette: Self.palette
            ),
            .attach(id), .detach(id), .resize(id, Grid(columns: 80, rows: 24)), .close(id, evenIfRunning: true),
            .quit(confirmed: [id, TerminalID()]), .quit(confirmed: [], saving: false, until: 5000), .clock, .systemExit,
            .reopen(id, folder: "/tmp/naïve folder"), .reopen(id, folder: "/tmp", isChosen: true),
            .answerHandoff(UUID(), allow: true), .answerHandoff(UUID(), allow: false),
            .connectWire(Wire(
                id: UUID(), first: WireEnd(terminal: id, agent: .claudeCode), second: WireEnd(terminal: TerminalID(), agent: .codex),
                firstAsks: true, secondAsks: false
            )),
            .disconnectWire(UUID()), .cancelQuestion(UUID()), .continueWire(UUID()),
            .formGroup(AgentGroup(id: UUID(), name: "Grupo \"1\"\n", members: [
                GroupMember(terminal: id, agent: .codex), GroupMember(terminal: TerminalID(), agent: nil),
                GroupMember(terminal: TerminalID(), agent: .antigravity, isOutside: true),
            ])),
            .joinGroup(UUID(), GroupMember(terminal: id, agent: .claudeCode)), .leaveGroup(UUID(), id), .dissolveGroup(UUID()),
            .continueGroup(UUID()), .eraseGroup(UUID()), .chat(.list(project: UUID(), after: nil)),
            .worktrees(folder: "/tmp/-loja \"2\";\naçaí"),
            .branches(folder: "/tmp/naïve folder"),
            .checkWorktree(WorktreePlan(
                project: "/tmp/a", start: .new(branch: "feat/\"a\"", from: .branch("main")), folder: "/wt/naïve folder"
            )),
            .createWorktree(WorktreePlan(project: "/tmp/a", start: .new(branch: "a", from: .commit("0a")), folder: "/wt/a")),
            .createWorktree(WorktreePlan(project: "/tmp/a", start: .existing(branch: "--detach"), folder: "/wt/a")),
            .compareWorktree(WorktreeCompareRequest(
                project: "/tmp/a", sourcePath: "/wt/filtros", sourceBranch: "feat/filtros", targetBranch: "main"
            )),
            .worktreeDiffSummary(WorktreeCompareRequest(
                project: "/tmp/a", sourcePath: "/wt/filtros", sourceBranch: "feat/filtros", targetBranch: "main"
            )),
            .inspectRemoval(
                folder: "/wt/naïve folder", worktree: WorktreeClaim(project: "/tmp/a", identity: "a@1.2"), projects: ["/tmp/a", "/b"]
            ),
            .removeWorktree(ticket: UUID()), .dismissStranded(UUID()),
            .startIntegration(WorktreeIntegrationPlan(
                project: "/tmp/naïve folder", sourcePath: "/wt/filtros", sourceBranch: "feat/\"a\"", targetBranch: "main",
                expectedSourceCommit: String(repeating: "0a", count: 20), expectedTargetCommit: String(repeating: "0b", count: 20)
            )),
            .readConflict(ConflictQuery(plan: conflictPlan, path: Data([0x61, 0x2F, 0xFF, 0x0A]))),
            .finishIntegration(ResolvedIntegration(plan: conflictPlan, choices: [
                ConflictChoice(path: Data("src/açaí".utf8), side: .source), ConflictChoice(path: Data([0xFF]), side: .target),
            ])),
            .finishIntegration(ResolvedIntegration(plan: conflictPlan, choices: [])),
            .inspectFolder("/tmp/-loja \"2\";\naçaí", .presence), .inspectFolder("/tmp/a", .git(knownCommit: nil)),
            .inspectFolder("/tmp/a", .git(knownCommit: String(repeating: "0a", count: 20))),
            .inspectFolder("/tmp/a", .git(knownCommit: nil, waitsForGit: true)),
        ]
        for request in requests {
            let call = try Message.readCall(Message.encode(request, n: 7).body)
            #expect(call.n == 7)
            #expect(call.request == request)
        }
    }

    @Test(arguments: [
        (FolderReport.missing, #"{"missing":{}}"#), (.volumeMissing, #"{"volumeMissing":{}}"#),
        (.denied, #"{"denied":{}}"#), (.notResponding, #"{"notResponding":{}}"#),
        (.ready(path: "/a", git: .notChecked), #"{"ready":{"git":{"notChecked":{}},"path":"\/a"}}"#),
        (.ready(path: "/a", git: .none), #"{"ready":{"git":{"none":{}},"path":"\/a"}}"#),
        (.ready(path: "/a", git: .unreadable), #"{"ready":{"git":{"unreadable":{}},"path":"\/a"}}"#),
        (
            .ready(path: "/a", git: .repository(branch: "main", hasCommits: true, firstCommit: "0a")),
            #"{"ready":{"git":{"repository":{"branch":"main","firstCommit":"0a","hasCommits":true}},"path":"\/a"}}"#
        ),
        (
            .ready(path: "/a", git: .repository(branch: nil, hasCommits: false, firstCommit: nil)),
            #"{"ready":{"git":{"repository":{"hasCommits":false}},"path":"\/a"}}"#
        ),
    ])
    func `the format of a folder report does not change`(report: FolderReport, json: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(report), as: UTF8.self) == json)
        #expect(try JSONDecoder().decode(FolderReport.self, from: Data(json.utf8)) == report)
    }

    @Test(arguments: [
        (WorktreeReport.noRepository, #"{"noRepository":{}}"#), (.unreadable, #"{"unreadable":{}}"#),
        (.repository([], .truncated), #"{"repository":{"extent":"truncated","worktrees":[]}}"#),
    ])
    func `the format of the worktrees does not change`(report: WorktreeReport, json: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(report), as: UTF8.self) == json)
        #expect(try JSONDecoder().decode(WorktreeReport.self, from: Data(json.utf8)) == report)
    }

    @Test func `the format of each worktree of a report does not change`() throws {
        let worktrees: [Worktree] = [
            Worktree(path: "/a", branch: "main", commit: "0a", isMain: true, isCurrent: true),
            Worktree(path: "/b", branch: nil, commit: "0b", folder: .volumeMissing),
            Worktree(path: "/c", branch: "c", commit: "0c", identity: "c@1.2"),
            Worktree(path: "/d", branch: "d", commit: "0d", identity: "d@1.2", creation: .unfinished),
        ]
        // Added up in one expression, the compiler gives up on them.
        let texts: [String] = [
            #"{"branch":"main","commit":"0a","folder":"ready","isCurrent":true,"isMain":true,"path":"/a"}"#,
            #"{"commit":"0b","folder":"volumeMissing","isCurrent":false,"isMain":false,"path":"/b"}"#,
            #"{"branch":"c","commit":"0c","folder":"ready","identity":"c@1.2","isCurrent":false,"isMain":false,"path":"/c"}"#,
            [
                #"{"branch":"d","commit":"0d","creation":"unfinished","folder":"ready","identity":"d@1.2","#,
                #""isCurrent":false,"isMain":false,"path":"/d"}"#,
            ].joined(),
        ]
        let json: String = #"{"repository":{"extent":"partial","worktrees":["# + texts.joined(separator: ",") + "]}}"
        try expect(WorktreeReport.repository(worktrees, .partial), json)
    }

    private func expect<Value: Codable & Equatable>(_ value: Value, _ json: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        #expect(String(decoding: try encoder.encode(value), as: UTF8.self) == json)
        #expect(try JSONDecoder().decode(Value.self, from: Data(json.utf8)) == value)
    }

    @Test func `the format of what it takes to make a worktree does not change`() throws {
        try expect(
            WorktreePlan(project: "/a", start: .new(branch: "b", from: .branch("main")), folder: "/b"),
            #"{"folder":"/b","project":"/a","start":{"new":{"branch":"b","from":{"branch":"main"}}}}"#
        )
        try expect(
            WorktreePlan(project: "/a", start: .existing(branch: "b"), folder: "/b"),
            #"{"folder":"/b","project":"/a","start":{"existing":{"branch":"b"}}}"#
        )
        try expect(BranchReport.unreadable, #"{"unreadable":{}}"#)
        try expect(
            BranchReport.branches([Branch(name: "a"), Branch(name: "b", isInUse: true, worktree: "/b")], isTruncated: true),
            #"{"branches":{"isTruncated":true,"list":[{"isInUse":false,"name":"a"},{"isInUse":true,"name":"b","worktree":"/b"}]}}"#
        )
        try expect(WorktreeCheck(problem: .branchInUse(folder: nil)), #"{"problem":{"branchInUse":null}}"#)
        try expect(WorktreeCheck(problem: nil), "{}")
        try expect(WorktreeCheck(problem: .nameConflict(branch: "feat")), #"{"problem":{"nameConflict":"feat"}}"#)
        try expect(
            WorktreeOutcome.failed(.branchInUse(folder: "/b"), leavesWorktree: false),
            #"{"failed":{"leavesWorktree":false,"problem":{"branchInUse":"/b"}}}"#
        )
        try expect(
            WorktreeOutcome.created(Worktree(path: "/b", branch: "b", commit: "0b")),
            #"{"created":{"branch":"b","commit":"0b","folder":"ready","isCurrent":false,"isMain":false,"path":"/b"}}"#
        )
    }

    @Test(arguments: [
        (WorktreeProblem.blankName, "blankName"), (.invalidName, "invalidName"), (.branchExists, "branchExists"),
        (.branchMissing, "branchMissing"), (.folderInvalid, "folderInvalid"), (.folderOccupied, "folderOccupied"),
        (.folderDenied, "folderDenied"), (.needsPrograms, "needsPrograms"), (.conditionalSettings, "conditionalSettings"),
        (.filesMissing, "filesMissing"), (.gitBusy, "gitBusy"), (.noSpace, "noSpace"), (.denied, "denied"),
        (.tooSlow, "tooSlow"), (.interrupted, "interrupted"), (.other, "other"),
    ])
    func `every reason not to make a worktree arrives as it left`(problem: WorktreeProblem, name: String) throws {
        try expect(WorktreeOutcome.failed(problem, leavesWorktree: true), #"{"failed":{"leavesWorktree":true,"problem":{"\#(name)":{}}}}"#)
    }

    @Test func `the format of what it takes to remove a worktree does not change`() throws {
        let id = "0A1B2C3D-0000-4000-8000-000000000000", ticket = try #require(UUID(uuidString: id))
        try expect(
            RemovalReport.clean(RemovalPreview(ticket: ticket, branch: "b", ignored: [".env", "a \"1\"\n.log", "node_modules/"])),
            #"{"clean":{"branch":"b","ignored":[".env","a \"1\"\n.log","node_modules/"],"ticket":"\#(id)"}}"#
        )
        try expect(RemovalReport.blocked(.gone, branch: nil), #"{"blocked":{"problem":{"gone":{}}}}"#)
        for (outcome, json) in [
            (.removed(branch: "b"), #"{"removed":"b"}"#), (.trashed(branch: "b"), #"{"trashed":"b"}"#), (.expired, #"{"expired":{}}"#),
            (.changed(.blocked(.terminals(2), branch: "b")), #"{"changed":{"blocked":{"branch":"b","problem":{"terminals":2}}}}"#),
            (.refused, #"{"refused":{}}"#),
            (.stranded(StrandedFolder(id: ticket, folder: "/b", place: "/.b/b")),
             #"{"stranded":{"folder":"/b","id":"\#(ticket)","mayBeInTrash":false,"place":"/.b/b"}}"#),
            (.stranded(StrandedFolder(id: ticket, folder: "/b", place: nil, mayBeInTrash: true)),
             #"{"stranded":{"folder":"/b","id":"\#(ticket)","mayBeInTrash":true}}"#),
        ] as [(RemovalOutcome, String)] { try expect(outcome, json) }
    }

    private var runningChat: RunningChat {
        RunningChat(
            identity: .init(chat: .init(id: UUID(), project: nil), instance: UUID(), turn: UUID()), provider: .codex, title: "Blue \"sample\"",
            folder: "/workspace/example", activity: .waiting
        )
    }

    /// The window also asks services from before the chats to end.
    @Test func `without a chat, quit is written and read as before there were chats`() throws {
        func text(_ value: some Encodable) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        let id = TerminalID(), chat = runningChat
        #expect(try text(Request.quit(confirmed: [id])) == #"{"quit":{"confirmed":["\#(id.value)"],"saving":true}}"#)
        let busy = #"{"busy":{"_0":[{"folder":"/tmp","id":"\#(id.value)","program":"npm"}]}}"#
        let result = QuitResult.busy([RunningProgram(id: id, program: "npm", folder: "/tmp")])
        #expect(try text(result) == busy && text(QuitResult.ended) == #"{"ended":{}}"#)
        #expect(try JSONDecoder().decode(QuitResult.self, from: Data(busy.utf8)) == result)
        let request = Request.quit(confirmed: [], chats: [chat.identity], saving: false, until: 7)
        #expect(try Message.readCall(Message.encode(request, n: 1).body).request == request)
    }

    @Test(arguments: [
        (RemovalProblem.terminals(3), #"{"terminals":3}"#), (.chats(2), #"{"chats":2}"#), (.changes(files: 2, untracked: 1), #"{"changes":{"files":2,"untracked":1}}"#),
        (.git(.branchInUse(folder: "/b")), #"{"git":{"branchInUse":"/b"}}"#), (.git(.gitBusy), #"{"git":{"gitBusy":{}}}"#),
        (.terminalsUnknown, #"{"terminalsUnknown":{}}"#), (.inUse, #"{"inUse":{}}"#), (.operationUnderway, #"{"operationUnderway":{}}"#),
        (.hiddenFiles, #"{"hiddenFiles":{}}"#), (.mainWorktree, #"{"mainWorktree":{}}"#), (.projectWorktree, #"{"projectWorktree":{}}"#),
        (.locked, #"{"locked":{}}"#), (.detached, #"{"detached":{}}"#), (.gone, #"{"gone":{}}"#), (.linked, #"{"linked":{}}"#),
        (.hasSubmodule, #"{"hasSubmodule":{}}"#), (.extraRecord, #"{"extraRecord":{}}"#),
        (.hasRepository, #"{"hasRepository":{}}"#), (.hasDisk, #"{"hasDisk":{}}"#),
        (.tooManyIgnored, #"{"tooManyIgnored":{}}"#), (.tooManyFiles, #"{"tooManyFiles":{}}"#),
    ])
    func `every reason not to remove a worktree arrives as it left`(problem: RemovalProblem, json: String) throws {
        try expect(RemovalReport.blocked(problem, branch: "b"), #"{"blocked":{"branch":"b","problem":\#(json)}}"#)
    }

    @Test func `what the service answers and tells comes back equal after encoding`() throws {
        let id = TerminalID()
        let state = TerminalState(
            id: id, project: UUID(), pid: 0, folder: "/tmp", branch: "main", shell: "zsh", agent: .codex, program: nil,
            grid: Grid(columns: 62, rows: 13), situation: .folderMissing, hidesInput: true, wireRole: .notLinked
        )
        func roundTrip<R: Codable & Sendable>(_ response: R) throws -> R {
            try Message.readResponse(Message.encode(.success(response), n: 1).body, as: R.self)
        }
        for previous in [Session.Previous.ok, .unreadable, .newerVersion] {
            let stranded = StrandedFolder(id: UUID(), folder: "/b", place: "/.b/b")
        let session = Session(terminals: [state], previous: previous, lost: 2, stranded: [stranded])
            #expect(try roundTrip(session) == session)
        }
        for result in [QuitResult.ended, .busy([
            RunningProgram(id: id, program: "npm", folder: "/tmp"), RunningProgram(id: id, program: nil, folder: "/tmp"),
        ]), .busy([], chats: [runningChat])] { #expect(try roundTrip(result) == result) }
        let wire = Wire(
            id: UUID(), first: WireEnd(terminal: id, agent: .antigravity), second: WireEnd(terminal: TerminalID(), agent: .codex),
            firstAsks: true, secondAsks: false
        )
        for outcome in [WireOutcome.connected(LiveWire(wire: wire)), .exists(wire.id), .refused(.tooMany, terminal: nil)]
            + WireDenial.allCases.map({ .refused($0, terminal: id) }) { #expect(try roundTrip(outcome) == outcome) }
        #expect(try roundTrip(WireCut(alreadyGone: [wire.id])) == WireCut(alreadyGone: [wire.id]))
        let states: [AgentQuestion.State] = AgentQuestion.Waiting.allCases.map { .waiting($0) } + [.delivered]
            + AgentQuestion.Unanswered.allCases.map { .unanswered($0) } + AgentQuestion.Undelivered.allCases.map { .notDelivered($0) }
            + [.answered("olá\n\"", at: Date(timeIntervalSince1970: 2000), isLate: true)]
        let questions = states.map { state in
            AgentQuestion(
                id: UUID(), wire: wire.id, number: 14, from: id, text: "por quê?", askedAt: Date(timeIntervalSince1970: 1000),
                deliveredAt: Date(timeIntervalSince1970: 1500), state: state
            )
        }
        for event in [
            Event.storage(saved: false), .storage(saved: true), .textRemoval(done: false), .textRemoval(done: true),
            .replacementRefused, .changed(state), .handoffSettled(UUID()),
            .handoffRefused(HandoffRefusal(terminal: state.id, from: [.claudeCode, .antigravity], to: .codex, reason: .notGathered)),
            .handoffRefused(HandoffRefusal(terminal: state.id, from: [], to: .antigravity, reason: .unreadable)),
            .handoffRefused(HandoffRefusal(terminal: state.id, from: [.antigravity], to: .codex, reason: .toResume)),
            .handoffRefused(HandoffRefusal(terminal: state.id, from: [.codex], to: .claudeCode, reason: .shared)),
            .handoffAsked(HandoffQuestion(
                id: UUID(), terminal: id, from: [.claudeCode, .antigravity], to: .codex, leftOutBeginning: true
            )),
            .wire(LiveWire(wire: wire, isPaused: true)),
        ] + WireEnding.allCases.map { Event.wireEnded(wire.id, $0) } + questions.map(Event.wireQuestion) {
            #expect(try Message.readEvent(Message.encode(event).body) == event)
        }
        #expect(throws: NexoError.storageFailed) {
            try Message.readResponse(Message.encode(Result<Done, NexoError>.failure(.storageFailed), n: 1).body, as: Done.self)
        }
    }

    @Test func `what is told of a group comes back equal, also at its largest`() throws {
        func roundTrip<R: Codable & Sendable>(_ response: R) throws -> R {
            try Message.readResponse(Message.encode(.success(response), n: 1).body, as: R.self)
        }
        let terminal = TerminalID(), date = Date(timeIntervalSince1970: 1000)
        let group = LiveGroup(id: UUID(), project: UUID(), name: "Filtros", members: [
            LiveMember(terminal: terminal, agent: .claudeCode, role: .asksAndAnswers, isAllowed: true),
            LiveMember(terminal: TerminalID(), agent: nil, role: .noAgent, isAllowed: false),
            LiveMember(terminal: TerminalID(), isOutside: true, agent: .antigravity, role: .onlyAsks, isAllowed: true),
        ], isPaused: true)
        var denials: [GroupDenial] = WireDenial.allCases.map { .terminal(terminal, $0) }
        denials += [.inOtherGroup(terminal, group: UUID()), .tooFew, .full, .tooMany, .gone]
        for outcome in [GroupOutcome.done(group)] + denials.map({ .refused($0) }) { #expect(try roundTrip(outcome) == outcome) }
        for leaving in [GroupLeaving.left(WireCut(alreadyGone: [UUID()])), .wouldEnd] { #expect(try roundTrip(leaving) == leaving) }

        // Each one of these takes six bytes on the way.
        let largest = String(repeating: "\u{1}", count: AgentRequest.maxText)
        let from = GroupSpeaker(terminal: terminal, agent: .claudeCode, folder: "loja", branch: "feat/a")
        func question(_ states: [AgentQuestion.State]) -> GroupQuestion {
            GroupQuestion(
                id: UUID(), group: group.id, number: 3, from: from, text: largest, askedAt: date, isToAll: true,
                receipts: states.map {
                    GroupReceipt(to: GroupSpeaker(terminal: TerminalID(), agent: .codex, folder: "b", branch: nil), deliveredAt: date, state: $0)
                }
            )
        }
        let answered = question(Array(repeating: .answered(largest, at: date, isLate: false), count: AgentGroup.maxMembers))
        #expect(try Message.encode(.groupQuestion(answered)).body.count < Frame.serviceToWindowLimit)
        let states: [AgentQuestion.State] = AgentQuestion.Waiting.allCases.map { .waiting($0) } + [.delivered]
            + AgentQuestion.Unanswered.allCases.map { .unanswered($0) } + AgentQuestion.Undelivered.allCases.map { .notDelivered($0) }
        let ended = GroupEnding.allCases.map { reason in
            EndedGroup(id: group.id, project: group.project, name: "a", reason: reason, endedAt: date, hasConversation: reason != .dissolved)
        }
        var events: [Event] = [.group(group), .groupErased(group.id), .groupQuestion(answered), .groupQuestion(question(states))]
        events += ended.map { .groupEnded($0) }
        for event in events { #expect(try Message.readEvent(Message.encode(event).body) == event) }
        // Without the mark, nothing of it goes, and nothing is withheld.
        #expect(try String(decoding: JSONEncoder().encode(answered.receipts[0]), as: UTF8.self).contains("isWithheld") == false)
        var withheld = question([.answered("a", at: date, isLate: false)])
        withheld.receipts[0].isWithheld = true
        #expect(try Message.readEvent(Message.encode(.groupQuestion(withheld)).body) == .groupQuestion(withheld))
        // What was asked of all goes on for as long as one of them did not get it.
        #expect(question([.delivered, .waiting(.paused)]).isWaiting && !question([.delivered, .notDelivered(.queueFull)]).isWaiting)
    }

    @Test func `who takes part in a group is said by what its agent can do and by what the person allowed`() {
        for role in WireRole.allCases {
            for isAllowed in [false, true] {
                for isOutside in [false, true] {
                    let member = LiveMember(terminal: TerminalID(), isOutside: isOutside, agent: nil, role: role, isAllowed: isAllowed)
                    let asks = role == .onlyAsks || role == .asksAndAnswers
                    #expect(member.mayAsk == (isAllowed && asks) && member.needsConfirmation == (!isAllowed && asks))
                    #expect(member.mayBeAsked == (isAllowed && !isOutside && role == .asksAndAnswers))
                }
            }
        }
    }

    @Test func `the names a service of another version sends arrive without controls`() async throws {
        let (raw, service) = try pair()
        let client = NexoClient(channel: Channel(descriptor: raw, inputLimit: Frame.serviceToWindowLimit)) { _ in }
        async let hello = client.hello()
        let call = try Message.readCall(try #require(try await service.next()).body)
        service.send(try Message.encode(.success(HelloResponse(version: 99, terminals: [
            .init(program: "cla\u{1B}ude", folder: "/tmp/\u{202E}ap\u{07}i"),
        ])), n: call.n))
        #expect(try await hello.terminals == [.init(program: "claude", folder: "/tmp/api")])
        client.close()
        service.close()
    }

    @Test func `a request that is cancelled leaves nobody waiting, and its late answer is ignored`() async throws {
        let (raw, service) = try pair()
        let client = NexoClient(channel: Channel(descriptor: raw, inputLimit: Frame.serviceToWindowLimit)) { _ in }
        let cancelled = Task { try await client.request(.clock, as: Int.self, isCancellable: true) }
        let call = try Message.readCall(try #require(try await service.next()).body)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }

        async let answer = client.request(.clock, as: Int.self, isCancellable: true)
        let next = try Message.readCall(try #require(try await service.next()).body)
        service.send(try Message.encode(.success(1), n: call.n))
        service.send(try Message.encode(.success(2), n: next.n))
        #expect(try await answer == 2)
        client.close()
        service.close()
    }

    @Test func `cancelling a request whose answer arrived changes nothing`() async throws {
        let (raw, service) = try pair()
        let client = NexoClient(channel: Channel(descriptor: raw, inputLimit: Frame.serviceToWindowLimit)) { _ in }
        let (arrivals, arrival) = AsyncStream.makeStream(of: Int.self)
        let (gate, opening) = AsyncStream.makeStream(of: Void.self)
        let request = Task {
            try await client.request(.clock, as: Int.self, isCancellable: true) { answer in
                arrival.yield(answer)
                for await _ in gate { break }
            }
        }
        let call = try Message.readCall(try #require(try await service.next()).body)
        service.send(try Message.encode(.success(7), n: call.n))
        for await answer in arrivals {
            #expect(answer == 7)
            break
        }
        request.cancel()
        opening.yield()
        #expect(try await request.value == 7)
        client.close()
        service.close()
    }

    @Test func `an unknown request is read without a request, and broken JSON is refused`() throws {
        let unknown = try Message.readCall(Data(#"{"n":3,"body":{"nonexistent":{}}}"#.utf8))
        #expect(unknown.n == 3)
        #expect(unknown.request == nil)
        #expect(throws: NexoError.invalidFrame) { try Message.readCall(Data("{".utf8)) }
    }

    // MARK: Frames

    private func pair(limit: Int = Frame.windowToServiceLimit) throws -> (Int32, Channel) {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        return (ends[0], Channel(descriptor: ends[1], inputLimit: limit))
    }

    /// A service on its way out closes each connection at once. Without care, macOS ends whoever writes to it.
    @Test func `writing to a side that closed before the channel existed only closes the channel`() async throws {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        close(ends[0])
        let client = NexoClient(channel: Channel(descriptor: ends[1], inputLimit: Frame.serviceToWindowLimit)) { _ in }
        await #expect(throws: NexoError.channelClosed) { try await client.hello() }
    }

    @Test func `a frame split byte by byte arrives whole, and so does the next one`() async throws {
        let (raw, channel) = try pair()
        defer { close(raw) }
        let frames = [
            try Message.encode(.hello(version: 1), n: 1),
            Frame(kind: .input, terminal: TerminalID(), bytes: Data("ação".utf8)),
        ]
        for byte in frames.map(\.encoded).joined() {
            #expect(withUnsafeBytes(of: byte) { write(raw, $0.baseAddress, 1) } == 1)
        }
        for frame in frames { #expect(try await channel.next() == frame) }
        channel.close()
    }

    @Test(arguments: [
        [0x00, 0x10, 0x00, 0x01, 0x01], // 1 MiB + 1 byte
        [0xFF, 0xFF, 0xFF, 0xFF, 0x01],
        [0x00, 0x00, 0x00, 0x20, 0x09], // a kind that does not exist
        [0x00, 0x00, 0x00, 0x04, 0x02], // input without room for the id
    ] as [[UInt8]])
    func `a bad header closes the connection without waiting for the body`(header: [UInt8]) async throws {
        let (raw, channel) = try pair()
        defer { close(raw) }
        #expect(write(raw, header, header.count) == header.count)
        await #expect(throws: NexoError.invalidFrame) { try await channel.next() }
        var byte: UInt8 = 0
        #expect(read(raw, &byte, 1) == 0)
    }

    @Test func `the largest allowed body passes`() async throws {
        let (raw, channel) = try pair()
        let other = Channel(descriptor: raw, inputLimit: Frame.serviceToWindowLimit)
        let frame = Frame(kind: .input, body: Data(repeating: 7, count: Frame.windowToServiceLimit))
        other.send(frame)
        #expect(try await channel.next() == frame)
        other.close()
        #expect(try await channel.next() == nil)
        channel.close()
    }

    @Test func `discarding the text keeps the responses and reports when drained`() async throws {
        let (raw, channel) = try pair()
        let reader = Channel(descriptor: raw, inputLimit: Frame.serviceToWindowLimit)
        let id = TerminalID()
        for _ in 0..<200 { channel.send(Frame(kind: .output, terminal: id, bytes: Data(count: 64 << 10))) }
        let response = try Message.encode(.success(Done()), n: 9)
        channel.send(response)
        #expect(channel.queuedBytes > 8 << 20)
        // Before the discard: what is left may go out at once, and that is told only once.
        let (drained, notify) = AsyncStream.makeStream(of: Void.self)
        channel.whenDrained { notify.yield() }
        #expect(channel.discardOutput() == [id])
        #expect(channel.queuedBytes < 100 << 10)

        var received: [Frame] = []
        while received.last != response { received.append(try #require(try await reader.next())) }
        #expect(received.count < 200)
        for await _ in drained { break }
        channel.close()
        reader.close()
    }

    @Test func `a discard keeps the snapshot, and there is room for another once it goes out`() async throws {
        let (raw, channel) = try pair()
        let shown = TerminalID(), printing = TerminalID()
        let snapshot = Frame(kind: .snapshot, terminal: shown, bytes: Data(count: 4 << 20))
        #expect(channel.canTakeSnapshot)
        channel.send(Frame(kind: .output, terminal: printing, bytes: Data(count: 1 << 20)))
        channel.send(snapshot)
        channel.send(Frame(kind: .output, terminal: printing, bytes: Data(count: 1 << 20)))
        #expect(channel.queuedBytes < 3 << 20)
        #expect(channel.discardOutput() == [printing])
        #expect(!channel.canTakeSnapshot)

        let (progressed, notify) = AsyncStream.makeStream(of: Void.self)
        channel.whenDrained { notify.yield() }
        let reader = Channel(descriptor: raw, inputLimit: Frame.serviceToWindowLimit)
        // The first output may have started to go out before the discard.
        var received = try #require(try await reader.next())
        if received.kind == .output { received = try #require(try await reader.next()) }
        #expect(received == snapshot)
        for await _ in progressed where channel.canTakeSnapshot { break }
        #expect(channel.queuedBytes == 0)
        channel.close()
        reader.close()
    }

    @Test func `the palette needs 16 colors, and the grid has limits`() {
        var short = Self.palette
        short.ansi.removeLast()
        #expect(Self.palette.isValid && !short.isValid)
        #expect(Grid(columns: 2, rows: 1).isValid && Grid(columns: 500, rows: 300).isValid)
        for (columns, rows) in [(1, 1), (2, 0), (-1, 5), (501, 30), (80, 301)] {
            #expect(!Grid(columns: columns, rows: rows).isValid)
        }
    }

    @Test func `an outside name loses controls and is cut at 80`() {
        #expect(CleanName.clean("\u{07}\u{1B}\u{202E}" + String(repeating: "a", count: 100)) == String(repeating: "a", count: 80))
        #expect(CleanName.clean("ação") == "ação")
    }

    @Test func `what is not seen in a name may have a sign in its place`() {
        #expect(CleanName.withSigns("a\tb\r\n\u{1B}c\u{7F}\u{202E}d\u{2028}") == "a␉b␍␊␛c\u{FFFD}\u{FFFD}d\u{FFFD}")
        #expect(CleanName.withSigns("~/Minha ação") == "~/Minha ação")
    }
}

@Suite struct SequenceTests {
    private func pieces(_ chunks: [[UInt8]]) -> [String] {
        var splitter = SequenceSplitter()
        var output: [String] = []
        for chunk in chunks {
            splitter.split(chunk) { piece in
                func text(_ bytes: some Sequence<UInt8>) -> String { String(decoding: Array(bytes), as: UTF8.self) }
                switch piece {
                case .text(let bytes):
                    // Joins neighboring texts: where the text is split does not matter.
                    if let last = output.last, last.hasPrefix("t:") {
                        output[output.count - 1] = last + text(bytes)
                    } else {
                        output.append("t:" + text(bytes))
                    }
                case .csi(let bytes): output.append("c:" + text(bytes))
                case .osc(let bytes, let terminator): output.append("o:" + text(bytes) + "|\(terminator.count)")
                case .other(let bytes): output.append("x:" + text(bytes))
                }
            }
        }
        return output
    }

    @Test func `splitting the output at any byte gives the same pieces`() {
        let output = Array("ação 🐈\u{1B}[1;31mx\u{1B}]11;?\u{07}y\u{1B}]52;c;AAAA\u{1B}\\\u{1B}7\u{1B}(B\u{1B}P$q\u{1B}\\\u{1B}_Gx\u{1B}\\end".utf8)
        let expected = [
            "t:ação 🐈", "c:\u{1B}[1;31m", "t:x", "o:11;?|1", "t:y", "o:52;c;AAAA|2",
            "x:\u{1B}7", "x:\u{1B}(B", "x:\u{1B}P$q\u{1B}\\", "t:end",
        ]
        #expect(pieces([output]) == expected)
        #expect(pieces(output.map { [$0] }) == expected)
        for cut in output.indices {
            #expect(pieces([Array(output[..<cut]), Array(output[cut...])]) == expected)
        }
    }

    @Test func `what is incomplete is held`() {
        #expect(pieces([Array("a\u{1B}[3".utf8)]) == ["t:a"])
        #expect(pieces([[0x61, 0xC3]]) == ["t:a"])
        #expect(pieces([Array("\u{1B}]0;title".utf8)]) == [])
    }

    @Test func `a huge string is discarded without swallowing what comes next`() {
        let huge = Array("\u{1B}]52;c;".utf8) + Array(repeating: 0x41, count: 1 << 20) + [0x07] + Array("ok".utf8)
        #expect(pieces([huge]) == ["t:ok"])
    }

    /// To the engine the others are images, promises Nexo does not keep, or a way to print past `CellTextLimit`.
    @Test func `of the DCS only a short state query passes`() {
        for query in ["m", " q", "\"p", "r"] {
            #expect(pieces([Array("\u{1B}P$q\(query)\u{1B}\\end".utf8)]) == ["x:\u{1B}P$q\(query)\u{1B}\\", "t:end"])
        }
        for content in [
            "", "q", "q!9~", "0;1;q~", "+q544E", "1+q544E", "\u{19}\u{330}", "\u{19}$qm", "$\u{19}qm", "$q\u{19}m", "$q\u{330}",
            "$q\u{7F}", "$q" + String(repeating: "m", count: 100), "1$r0m", "tmux;",
        ] {
            let output = Array("\u{1B}P\(content)\u{1B}\\end".utf8)
            #expect(pieces([output]) == ["t:end"], "\(content.debugDescription)")
            #expect(pieces(output.map { [$0] }) == ["t:end"], "\(content.debugDescription)")
        }
    }

    /// The only way a program has to change the grid. The other modes of the same sequence stay.
    @Test func `the modes that change the number of columns do not pass`() {
        for (sequence, passed) in [
            ("?40h", nil), ("?3h", nil), ("?3l", nil), ("?40l", nil), ("?040h", nil), ("?40;3h", nil), ("?40:3h", nil),
            ("?3;4l", "?4l"), ("?1;40;3;2004h", "?1;2004h"), ("?;40h", "?h"),
            ("3h", "3h"), ("40h", "40h"), ("?h", "?h"), ("?30;403h", "?30;403h"), ("?40$p", "?40$p"), ("?3$p", "?3$p"),
        ] as [(String, String?)] {
            let output = Array("\u{1B}[\(sequence)end".utf8)
            let expected = (passed.map { ["c:\u{1B}[\($0)"] } ?? []) + ["t:end"]
            #expect(pieces([output]) == expected, "\(sequence)")
            #expect(pieces(output.map { [$0] }) == expected, "\(sequence)")
        }
    }

    /// What is discarded for being too long is the same whether the sequence comes whole or not.
    @Test(arguments: 4090...4100)
    func `the size limit of a sequence does not depend on the chunks`(size: Int) {
        let output = Array(("\u{1B}[" + String(repeating: "1", count: size) + "mend").utf8)
        #expect(pieces([output]) == pieces(output.map { [$0] }))
    }

    @Test func `one sequence interrupts another`() {
        #expect(pieces([Array("\u{1B}]0;x\u{1B}[mend".utf8)]) == ["c:\u{1B}[m", "t:end"])
        #expect(pieces([Array("\u{1B}[3\u{18}end".utf8)]) == ["t:end"])
    }

    @Test func `a byte outside ASCII cancels the sequence, and the text goes on whole`() {
        // The UTF-8 of "ß" and of "”" ends in the bytes that open an 8-bit APC and OSC.
        for text in ["ßend", "”end", "🐈end"] {
            for opening in ["\u{1B}", "\u{1B}(", "\u{1B}[3"] {
                let output = Array((opening + text).utf8)
                #expect(pieces([output]) == ["t:" + text])
                #expect(pieces(output.map { [$0] }) == ["t:" + text])
            }
        }
        #expect(pieces([Array("\u{1B}]0;ß”\u{07}\u{1B}]11;ß\u{07}end".utf8)]) == ["o:0;ß”|1", "o:11;ß|1", "t:end"])
    }
}

@Suite struct CellTextLimitTests {
    private static let accent = "\u{301}"

    /// What passes when the cell has the sizes given, in the order they are asked for, and what had passed at each one.
    private func pass(_ chunks: [String], sizes: [Int]) -> (text: String, measuredAfter: [String]) {
        var limit = CellTextLimit(), text = "", measuredAfter: [String] = [], sizes = sizes[...]
        for chunk in chunks {
            limit.pass(Array(chunk.utf8)[...], cellSize: {
                measuredAfter.append(text)
                return sizes.popFirst() ?? 0
            }, deliver: { text += String(decoding: $0, as: UTF8.self) })
        }
        return (text, measuredAfter)
    }

    @Test func `ASCII passes without measuring, and so do the marks that fit`() {
        let accents = String(repeating: Self.accent, count: 31)
        let (text, measuredAfter) = pass(["ls\r\n\u{7F}a", accents, "b" + accents], sizes: [])
        #expect(text.utf8.elementsEqual(("ls\r\n\u{7F}a" + accents + "b" + accents).utf8))
        #expect(measuredAfter.isEmpty)
    }

    @Test func `what does not fit is dropped without measuring again, up to the next ASCII`() {
        let accents = String(repeating: Self.accent, count: 31), many = String(repeating: Self.accent, count: 1000)
        let (text, measuredAfter) = pass(["a" + accents + many, many, "b" + Self.accent], sizes: [32])
        #expect(text.utf8.elementsEqual(("a" + accents + "b" + Self.accent).utf8))
        #expect(measuredAfter.count == 1)
        #expect(measuredAfter.first?.utf8.elementsEqual(("a" + accents).utf8) == true)
    }

    @Test func `after a control the cell is measured again`() {
        let (text, measuredAfter) = pass(["b\u{08}" + Self.accent, "b\u{08}" + Self.accent], sizes: [31, 32])
        #expect(text.utf8.elementsEqual(("b\u{08}" + Self.accent + "b\u{08}").utf8))
        #expect(measuredAfter.count == 2)
    }

    @Test func `after a sequence the cell is measured again`() {
        var limit = CellTextLimit(), measures = 0
        for _ in 0..<2 {
            limit.pass(Array("a\u{301}".utf8)[...], cellSize: { measures += 1; return 1 }, deliver: { _ in })
        }
        #expect(measures == 0)
        limit.cursorMayHaveMoved()
        limit.pass(Array(Self.accent.utf8)[...], cellSize: { measures += 1; return 1 }, deliver: { _ in })
        #expect(measures == 1)
    }

    @Test func `wide text measures once in a while and passes whole`() {
        let wide = String(repeating: "日本", count: 320)
        let (text, measuredAfter) = pass([wide], sizes: Array(repeating: 1, count: 100))
        #expect(text == wide)
        #expect((20...22).contains(measuredAfter.count))
    }

    @Test func `broken UTF-8 passes as it came`() {
        let bytes: [UInt8] = [0xCC, 0x61, 0xF0, 0x81, 0x9F, 0xCC, 0x81, 0xFF, 0xE2]
        var limit = CellTextLimit(), output: [UInt8] = []
        limit.pass(bytes[...], cellSize: { 1 }, deliver: { output += $0 })
        #expect(output == bytes)
    }

    @Test func `the cell measured is the one the next mark joins`() {
        let sizes = [40, 1, 50, 2], secondHalves: Set = [1]
        func size(_ cursor: Int, pendingWrap: Bool) -> Int {
            CellTextLimit.cellSize(
                cursor: cursor, columns: sizes.count, isSecondHalf: secondHalves.contains, size: { sizes[$0] },
                pendingWrap: { pendingWrap }
            )
        }
        #expect(size(2, pendingWrap: false) == 40)
        #expect(size(3, pendingWrap: false) == 50)
        #expect(size(3, pendingWrap: true) == 2)
        #expect(size(0, pendingWrap: false) == 0)
        #expect(CellTextLimit.cellSize(
            cursor: 1, columns: 2, isSecondHalf: { _ in false }, size: { [3, 5][$0] },
            pendingWrap: { Issue.record("asked without need"); return false }
        ) == 5)
    }
}

@Suite struct ColorTests {
    private func interpret(_ colors: inout TerminalColors, _ osc: String) -> [String] {
        colors.interpret(osc: Array(osc.utf8)[...])
    }

    @Test func `one response per query`() {
        var colors = TerminalColors(palette: ProtocolTests.palette)
        #expect(interpret(&colors, "10;?") == ["10;rgb:2020/2121/2424"])
        #expect(interpret(&colors, "11;?") == ["11;rgb:ffff/ffff/ffff"])
        #expect(interpret(&colors, "10;?;?") == ["10;rgb:2020/2121/2424", "11;rgb:ffff/ffff/ffff"])
        #expect(interpret(&colors, "4;1;?;16;?;231;?;232;?") == [
            "4;1;rgb:0000/0000/0000", "4;16;rgb:0000/0000/0000", "4;231;rgb:ffff/ffff/ffff", "4;232;rgb:0808/0808/0808",
        ])
    }

    @Test func `a redefined color lasts until the theme changes or it is reset`() {
        var colors = TerminalColors(palette: ProtocolTests.palette)
        #expect(interpret(&colors, "11;#123456").isEmpty)
        #expect(interpret(&colors, "4;1;rgb:f/80/0000").isEmpty)
        #expect(colors.background == ColorValue(0x123456))
        #expect(colors.index(1) == ColorValue(0xFF8000))

        var copy = TerminalColors(palette: ProtocolTests.palette)
        var splitter = SequenceSplitter()
        splitter.split(colors.overrideSequences) { piece in
            if case .osc(let content, _) = piece { _ = copy.interpret(osc: content) }
        }
        #expect(copy.background == colors.background && copy.index(1) == colors.index(1))

        _ = interpret(&colors, "111")
        #expect(colors.background == ProtocolTests.palette.background)
        // A window that connects reports the theme again, and that is not a change.
        colors.apply(ProtocolTests.palette)
        #expect(colors.index(1) == ColorValue(0xFF8000))
        var other = ProtocolTests.palette
        other.background = ColorValue(0x1C1D20)
        colors.apply(other)
        #expect(colors.index(1) == ProtocolTests.black)
    }

    @Test(arguments: ["0;Codex", "52;c;Y2hhbmdlZA==", "8;;https://example.invalid", "11;red", "4;300;?", "4;1", "", ";", "11;#12345", "11;#çççççç"])
    func `what is not a color is ignored`(osc: String) {
        var colors = TerminalColors(palette: ProtocolTests.palette)
        #expect(interpret(&colors, osc).isEmpty)
        #expect(colors.overrideSequences.isEmpty)
    }
}
