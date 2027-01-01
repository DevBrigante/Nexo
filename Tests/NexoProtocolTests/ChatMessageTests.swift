import Foundation
@testable import NexoProtocol
import Testing

@Suite struct ChatMessageTests {
    private let chat = ChatDTO.Reference(id: UUID(), project: UUID())

    private func text<Value: Encodable>(_ value: Value) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func draft(_ text: String = "Veja a pasta \"açaí\"\n🙂") -> ChatDTO.Draft {
        ChatDTO.Draft(text: text, mentions: [
            .init(target: .path("Sources/naïve file.swift", isFolder: false), utf16Offset: 4),
            .init(target: .chat(ChatDTO.Reference(id: UUID(), project: nil), title: "Blue sample"), utf16Offset: 0),
        ], attachments: [.init(id: UUID(), name: "a.png", mediaType: "image/png", sizeBytes: 12, kind: .image)])
    }

    private var requests: [(name: String, request: ChatRequest)] {
        let selection = ChatDTO.Selection(accountID: UUID(), model: "sample-model", reasoning: .high, permission: .fullAccess)
        let change = ChatDTO.AccountChange(
            expecting: ChatDTO.SettingsRevision(source: "current", stamp: UUID()), kind: .add(provider: .codex, name: "Studio")
        )
        return [
            ("chatList", .list(project: nil, after: nil)), ("chatList", .list(project: UUID(), after: UUID())),
            ("chatOpen", .open(id: UUID(), place: .noProject, provider: .claudeCode)),
            ("chatOpen", .open(id: UUID(), place: .project(UUID(), worktree: nil), provider: .codex)),
            ("chatOpen", .open(id: UUID(), place: .project(UUID(), worktree: "feat@1.2"), provider: .antigravity)),
            ("chatAttach", .attach(chat)), ("chatAttach", .attach(ChatDTO.Reference(id: UUID(), project: nil))),
            ("chatPage", .page(chat, before: nil, limit: 50, parent: nil)),
            ("chatPage", .page(chat, before: 1 << 52, limit: 200, parent: UUID())),
            ("chatDetach", .detach(chat)), ("chatSaveDraft", .saveDraft(chat, draft(), expecting: UUID())),
            ("chatSaveDraft", .saveDraft(chat, nil, expecting: UUID())), ("chatSend", .send(chat, draft())),
            ("chatInterrupt", .interrupt(chat, turn: UUID())), ("chatResume", .resume(chat)),
            ("chatPermissionReply", .permissionReply(chat, turn: UUID(), question: UUID(), option: "accept")),
            ("chatSelect", .select(chat, selection, operation: UUID(), expecting: UUID(), isFullAccessConfirmed: true)),
            ("chatCatalog", .catalog(account: UUID(), refresh: true)), ("chatAccounts", .accounts(nil)), ("chatAccounts", .accounts(change)),
            ("chatAttachFile", .attachFile(chat, path: "/tmp/naïve file.png", mediaType: "image/png")),
            ("chatRename", .rename(chat, title: "Filtros \"novos\"")),
            ("chatArchive", .archive(chat, isArchived: true, isConfirmed: false)),
            ("chatArchive", .archive(chat, isArchived: false, isConfirmed: true)), ("chatDelete", .delete(chat, isConfirmed: true)),
            ("chatContext", .context(chat)), ("chatCompact", .compact(chat, operation: UUID())),
            ("chatSetAutoCompact", .setAutoCompact(chat, isOn: false)),
            ("chatCancelWaiting", .cancelWaiting(chat, message: UUID(), expecting: UUID())),
            ("chatAccountUsage", .accountUsage(UUID(), refresh: true)), ("chatSkills", .skills(chat, refresh: false)),
            ("chatMCPSettings", .mcpSettings(nil, nil)), ("chatMCPSettings", .mcpSettings(chat, nil)),
            ("chatMCPSettings", .mcpSettings(nil, .list(.save(server), operation: UUID(), expecting: .init(source: "missing", stamp: nil)))),
            ("chatMCPSettings", .mcpSettings(chat, .list(.setEnabled(UUID(), true), operation: UUID(), expecting: change.expecting))),
            ("chatMCPSettings", .mcpSettings(chat, .list(.remove(UUID()), operation: UUID(), expecting: change.expecting))),
            ("chatMCPSettings", .mcpSettings(chat, .chat(server: UUID(), isOn: false, expecting: UUID()))),
            ("chatAccounts", .accounts(.init(expecting: change.expecting, kind: .setUsageReading(UUID(), true)))),
        ]
    }

    private var server: ChatDTO.MCPServer {
        .init(
            name: "issues", project: UUID(), transport: .http(
                url: "https://mcp.example.com/v1", headers: [.init(name: "Authorization", value: "Bearer ${ISSUES_TOKEN}")]
            ), variables: ["ISSUES_REGION"], providers: [.claudeCode, .codex], isEnabled: true
        )
    }

    @Test func `chats tell of accounts, skills and servers from version 36 on`() throws {
        #expect(protocolVersion == 36)
        #expect(Set(requests.map(\.name)) == ChatRequest.names)
    }

    @Test func `every chat request comes back equal, with its own name`() throws {
        for (name, request) in requests {
            #expect(request.isValid)
            let frame = try Message.encode(.chat(request), n: 7)
            let call = try Message.readCall(frame.body)
            #expect(call.n == 7 && call.request == .chat(request))
            let body = try #require(try JSONSerialization.jsonObject(with: frame.body) as? [String: Any])
            #expect((body["body"] as? [String: Any])?.keys.map(\.self) == [name])
        }
        #expect(try text(Request.chat(.list(project: nil, after: nil))) == #"{"chatList":{}}"#)
        let id = UUID()
        #expect(try text(Request.chat(.attach(ChatDTO.Reference(id: id, project: nil)))) == #"{"chatAttach":{"chat":{"id":"\#(id)"}}}"#)
    }

    @Test(arguments: [
        #"{"chatCompact":{}}"#, #"{"chatSetAutoCompact":{"isOn":1}}"#, #"{"chatArchive":{}}"#, #"{"chatAttach":{}}"#, #"{"chatAttach":{"chat":"1"}}"#, #"{"chatList":{},"list":{}}"#,
        #"{"chatOpen":{"id":"x","place":{"noProject":{}},"provider":"codex"}}"#,
        #"{"chatOpen":{"id":"11111111-1111-4111-8111-111111111111","place":{"folder":{"_0":"/tmp"}},"provider":"codex"}}"#,
        #"{"chatOpen":{"id":"11111111-1111-4111-8111-111111111111","place":{"noProject":{}},"provider":"other"}}"#,
    ])
    func `what is not a request of chats is unknown, and the connection goes on`(_ body: String) throws {
        let call = try Message.readCall(Data(#"{"n":3,"body":\#(body)}"#.utf8))
        #expect(call.n == 3 && call.request == nil)
    }

    private var context: ChatDTO.Context {
        .init(
            usage: .init(used: 61_234, total: 200_000, threshold: 160_000, readAt: Date(timeIntervalSince1970: 3)), compaction: compaction,
            waiting: .init(revision: UUID(), message: draft()), autoCompact: false
        )
    }

    private var compaction: ChatDTO.Compaction {
        .init(
            id: UUID(), turnID: nil, origin: .manual, state: .completed, before: 150_000, after: nil, failure: nil,
            at: Date(timeIntervalSince1970: 4)
        )
    }

    private var snapshot: ChatDTO.Snapshot {
        let turn = ChatDTO.Turn(
            id: UUID(), messageID: UUID(), state: .unknown, failure: .processExited, startedAt: Date(timeIntervalSince1970: 1.5),
            isStopping: true
        )
        let summary = ChatDTO.Summary(
            chat: chat, provider: .codex, title: "Blue sample", isTitleManual: false, createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 2), isActive: true
        )
        let question = ChatDTO.Question(
            id: UUID(), turnID: turn.id, activityID: UUID(), subagentID: nil, kind: .command, toolName: "Shell", command: "echo fixture",
            changeSummary: nil, workingDirectory: "/workspace/example", input: nil, isIncomplete: false,
            options: [.init(id: "accept", label: "Accept", kind: .allowOnce), .init(id: "cancel", label: nil, kind: .cancel)], answer: nil
        )
        let child = ChatDTO.Subagent(
            id: UUID(), turnID: turn.id, parentID: nil, name: "Explore", task: "Look", result: nil, model: nil, isBackground: false,
            state: .running, isTranscriptIncomplete: true, startedAt: nil, endedAt: nil
        )
        return ChatDTO.Snapshot(
            epoch: UUID(), revision: 12, summary: summary, page: ChatDTO.Page(
                entries: [
                    .init(sequence: 1, changedAt: 1, item: .message(.init(
                        id: turn.messageID, turnID: turn.id, role: .user, text: "Olá", mentions: draft().mentions
                    ))),
                    .init(sequence: 2, changedAt: 4, item: .activity(.init(
                        id: UUID(), turnID: turn.id, parentID: nil, kind: .search, state: .running, label: "x"
                    ))),
                    .init(sequence: 3, changedAt: 3, item: .subagent(child)),
                    .init(sequence: 5, changedAt: 5, item: .compaction(compaction)),
                ], turns: [turn], hasMore: true, revision: 12
            ), turn: turn, live: [.init(messageID: UUID(), turnID: turn.id, parentID: nil, text: "Blu", isCut: true)], questions: [question],
            draft: .init(revision: UUID(), draft: draft()), selection: .init(
                revision: UUID(), desired: .init(accountID: UUID()), confirmedModel: "sample-model", confirmedPermission: .ask, status: .confirmed
            ), capabilities: .init(confirmsInterruption: true, permissions: [.ask], readsContext: true, compacts: true, readsUsage: true, listsSkills: true, takesServers: true, publishesArtifacts: true), connection: .ready, continuity: .resumable,
            isStorageFailing: false, recovery: .init(usedPrevious: true, lostTurns: 2), context: context
        )
    }

    @Test func `every answer comes back equal`() throws {
        let replies: [ChatReply] = [
            .list(.init(chats: [snapshot.summary], damaged: 1, unreadable: 2, newer: 3, next: UUID())), .chat(snapshot.summary),
            .snapshot(snapshot), .page(snapshot.page), .draftSaved(revision: UUID()),
            .sent(.init(messageID: UUID(), turnID: UUID(), isRepeated: true)), .answered(nil), .answered(.unconfirmed),
            .selection(snapshot.selection), .catalog(.init(
                models: [.init(id: "sample-model", name: "Sample", reasoning: [.low, .extra])], defaultModel: nil, permissions: [.ask],
                staleBecause: .signedOut
            )), .catalogUnavailable(.notInstalled), .accounts(.init(
                revision: .init(source: "missing", stamp: nil), accounts: [.init(id: UUID(), provider: .codex, name: "Studio", isEnabled: true)],
                favorites: [.init(accountID: UUID(), model: "sample-model")], defaultPermission: .ask, changed: UUID()
            )), .attached(draft().attachments[0]), .done, .refused(.mentionUnavailable),
            .deleted(.init(isComplete: false, session: .shared)), .refused(.stopUnconfirmed), .context(context),
            .context(.init()), .waiting(.init(revision: UUID(), message: draft())),
            .accountUsage(.init(account: UUID(), freshness: .stale, problem: .failed, windows: [.init(
                id: "codex.primary", group: "Sample", kind: .fiveHours, minutes: 300, usedPercent: 12.5,
                resetsAt: Date(timeIntervalSince1970: 1_900_000_000), readAt: Date(timeIntervalSince1970: 1_800_000_000)
            )])), .accountUsage(.init(account: UUID(), freshness: .unavailable, problem: .signedOut)),
            .skills(.init(freshness: .current, skills: [.init(
                name: "review", title: "Review", description: "Looks", argumentHint: "[file]", kind: .skill, source: .project, invocation: "$review"
            )], isIncomplete: true, readAt: Date(timeIntervalSince1970: 5))), .refused(.serverUnavailable),
            .mcpSettings(.init(revision: .init(source: "current", stamp: UUID()), servers: [server], chat: .init(
                revision: UUID(), uses: [.init(server: server.id, isOn: true, problem: .missingVariable), .init(server: UUID(), isOn: false)]
            ))),
        ]
        for reply in replies {
            let frame = try Message.encode(Result<ChatReply, NexoError>.success(reply), n: 1)
            #expect(try Message.readResponse(frame.body, as: ChatReply.self) == reply)
        }
        #expect(throws: NexoError.invalidResponse) { try JSONDecoder().decode(ChatReply.self, from: Data(#"{"other":{}}"#.utf8)) }
        #expect(throws: NexoError.invalidResponse) {
            try JSONDecoder().decode(ChatReply.self, from: Data(#"{"done":{},"refused":"busy"}"#.utf8))
        }
    }

    @Test func `every update comes back equal`() throws {
        let snapshot = snapshot
        let changes: [ChatDTO.Update.Change] = [
            .resync, .summary(snapshot.summary), .turn(try #require(snapshot.turn)), .entry(snapshot.page.entries[2], replacing: nil),
            .entry(snapshot.page.entries[0], replacing: UUID()), .text(snapshot.live[0]), .question(snapshot.questions[0]),
            .questionSettled(UUID(), .expired), .selection(snapshot.selection), .capabilities(snapshot.capabilities),
            .connection(.opening, .lost), .draft(revision: UUID()), .storage(isFailing: true), .context(context), .entry(snapshot.page.entries[3], replacing: nil),
        ]
        for (place, change) in changes.enumerated() {
            let event = Event.chatUpdate(.init(chat: chat.id, epoch: snapshot.epoch, revision: UInt64(place), change: change))
            #expect(try Message.readEvent(Message.encode(event).body) == event)
        }
    }

    @Test func `what is over the limits is refused before anybody looks at the chat`() {
        func isValid(_ request: ChatRequest) -> Bool { request.isValid }
        let long = String(repeating: "x", count: 5000)
        #expect(!isValid(.page(chat, before: nil, limit: 0, parent: nil)))
        #expect(!isValid(.page(chat, before: nil, limit: 201, parent: nil)))
        #expect(!isValid(.open(id: UUID(), place: .project(UUID(), worktree: ""), provider: .codex)))
        #expect(!isValid(.open(id: UUID(), place: .project(UUID(), worktree: long), provider: .codex)))
        #expect(!isValid(.attachFile(chat, path: "file.png", mediaType: "image/png")))
        #expect(!isValid(.attachFile(chat, path: "/" + long, mediaType: "image/png")))
        #expect(!isValid(.attachFile(chat, path: "/a\0b", mediaType: "image/png")))
        #expect(!isValid(.rename(chat, title: long)))
        #expect(!isValid(.permissionReply(chat, turn: UUID(), question: UUID(), option: "")))
        let many = (0..<33).map { ChatDTO.Mention(target: .path("a\($0)", isFolder: false), utf16Offset: 0) }
        #expect(!isValid(.send(chat, ChatDTO.Draft(text: "a", mentions: many))))
        #expect(!isValid(.saveDraft(chat, ChatDTO.Draft(text: "a", mentions: many), expecting: UUID())))
        #expect(isValid(.send(chat, ChatDTO.Draft(text: "a", mentions: Array(many.dropLast())))))
    }

    @Test func `the value of a variable never leaves the window`() {
        func isValid(_ transport: ChatDTO.MCPServer.Transport, variables: [String] = []) -> Bool {
            ChatRequest.mcpSettings(nil, .list(
                .save(.init(name: "issues", transport: transport, variables: variables, providers: [.codex], isEnabled: true)),
                operation: UUID(), expecting: .init(source: "missing", stamp: nil)
            )).isValid
        }
        func http(_ value: String, _ url: String = "https://mcp.example.com") -> ChatDTO.MCPServer.Transport {
            .http(url: url, headers: [.init(name: "Authorization", value: value)])
        }
        #expect(isValid(http("Bearer ${TOKEN}")) && isValid(http("${TOKEN}")) && isValid(.stdio(program: "/bin/x", arguments: []), variables: ["A_B"]))
        #expect(!isValid(http("Bearer " + "sample-value")) && !isValid(http("${TOKEN} sample-value")) && !isValid(http("")))
        #expect(!isValid(http("${TOKEN}", "https://\("person" + ":" + "sample")@mcp.example.com")))
        #expect(!isValid(.stdio(program: "/bin/x", arguments: []), variables: ["TOKEN=" + "sample-value"]))
        #expect(!isValid(.stdio(program: "/bin/x", arguments: Array(repeating: "a", count: 129))))
        #expect(!isValid(.stdio(program: "/bin/x", arguments: []), variables: (0...64).map { "V\($0)" }))
        #expect(!ChatRequest.mcpSettings(nil, .chat(server: UUID(), isOn: true, expecting: UUID())).isValid)
    }

    @Test func `a message with all the text it may have fits in a frame`() throws {
        // The worst that JSON makes of a text that a message takes.
        let text = String(repeating: "\"", count: 128 << 10)
        #expect(try Message.encode(.chat(.send(chat, ChatDTO.Draft(text: text))), n: .max).body.count < Frame.windowToServiceLimit)
    }

    @Test func `a request that the service would hang up on never leaves`() async throws {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        let service = Channel(descriptor: ends[0], inputLimit: Frame.windowToServiceLimit)
        let client = NexoClient(channel: Channel(descriptor: ends[1], inputLimit: Frame.serviceToWindowLimit)) { _ in }
        let huge = ChatDTO.Draft(text: String(repeating: "x", count: Frame.windowToServiceLimit))
        #expect(try await client.chat(.saveDraft(chat, huge, expecting: UUID())) == .refused(.tooLarge))
        #expect(try await client.chat(.page(chat, before: nil, limit: 0, parent: nil)) == .refused(.invalid))
        async let answer = client.chat(.detach(chat))
        let call = try Message.readCall(try #require(try await service.next()).body)
        #expect(call.request == .chat(.detach(chat)))
        service.send(try Message.encode(Result<ChatReply, NexoError>.success(.done), n: call.n))
        #expect(try await answer == .done)
        service.close()
    }
}
