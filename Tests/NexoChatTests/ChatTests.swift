import Foundation
import NexoChat
import Testing

@Suite struct ChatTests {
    @Test func acceptsOnlyDefinedTransitions() throws {
        var turn = sampleTurn()
        #expect(throws: ChatError.invalidTransition) { try turn.transition(to: .completed) }
        #expect(turn.state == .submitted)
        try turn.transition(to: .accepted)
        try turn.transition(to: .running)
        #expect(throws: ChatError.invalidTransition) { try turn.transition(to: .accepted) }
        #expect(throws: ChatError.invalidTransition) { try turn.transition(to: .running) }
        try turn.transition(to: .interrupted)
        #expect(!turn.state.isActive)
        #expect(throws: ChatError.invalidTransition) { try turn.transition(to: .completed) }
    }

    @Test func uncertaintyCanBeResolvedWithEvidence() throws {
        var turn = sampleTurn()
        try turn.transition(to: .unknown)
        #expect(!turn.state.isActive)
        #expect(throws: ChatError.invalidTransition) { try turn.transition(to: .submitted) }
        try turn.transition(to: .completed)
        #expect(turn.state == .completed)
    }

    @Test func recordMessageTurnAndActivityRoundTrip() throws {
        let workspace = UUID()
        let date = Date(timeIntervalSince1970: 100)
        let record = ChatRecord(
            id: sampleChat, workspaceID: workspace, worktreePath: sampleFolder,
            provider: .codex, title: "Blue sample", createdAt: date, nativeSessionID: "session-1"
        )
        let turn = sampleTurn()
        let parent = ChatActivity(turnID: turn.id, kind: .subagent, state: .running)
        let child = ChatActivity(turnID: turn.id, parentID: parent.id, kind: .tool, state: .pending)
        let attachment = ChatAttachment(name: "sample.txt", mediaType: "text/plain", sizeBytes: 12, kind: .document)
        let mention = ChatMention(
            targetChatID: UUID(), targetWorkspaceID: workspace, throughSequence: 42,
            snapshotTitle: "Other sample", utf16Offset: 5
        )
        let message = ChatMessage(
            id: sampleMessage, turnID: turn.id, role: .user, text: "Read this", attachments: [attachment], mentions: [mention]
        )
        let request = ChatPermissionRequest(turnID: turn.id, activityID: child.id, kind: .tool)
        try roundTrip(record)
        try roundTrip(turn)
        try roundTrip(child)
        try roundTrip(message)
        try roundTrip(request)
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        #expect(try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)) == value)
    }

    @Test func rejectsInvalidLinesAndDuplicateKeysBeforeChangingState() throws {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .codex)
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        #expect(throws: ChatError.malformedLine) { try adapter.receive(Data([123, 34, 255, 34, 125])) }
        #expect(throws: ChatError.malformedLine) { try adapter.read("{") }
        #expect(throws: ChatError.malformedLine) { try adapter.read("[{}]") }
        #expect(throws: ChatError.malformedLine) { try adapter.read(#"{"id":1,"result":{"userAgent":"test",}}"#) }
        #expect(throws: ChatError.malformedLine) { try adapter.read("{}\n{}") }
        #expect(throws: ChatError.malformedLine) { try adapter.read(#"{"id":7,"\u0069d":1,"result":{"userAgent":"test"}}"#) }
        #expect(throws: ChatError.malformedLine) { try adapter.read(#"{"id":1,"result":{"userAgent":"test","userAgent":"other"}}"#) }
        #expect(throws: ChatError.malformedLine) { try adapter.read(#"{"id":true,"result":{"userAgent":"test"}}"#) }
        #expect(throws: ChatError.limitExceeded) {
            try adapter.receive(Data(repeating: 32, count: ChatAdapter.maximumLineBytes + 1))
        }
        let initReply = try adapter.read(#"{"id":1,"result":{"userAgent":"example"}}"# + "\r\n")
        #expect(initReply.writes.count == 2)
    }

    @Test func outgoingOversizeIsAtomicAndConnectionLossLeavesUncertainty() throws {
        var adapter = try Codex_0_180_0.ready()
        let turn = sampleTurn()
        #expect(throws: ChatError.limitExceeded) {
            try adapter.apply(.send(turn: turn, text: String(repeating: "\u{1}", count: 50_000)))
        }
        let written = try adapter.apply(.send(turn: turn, text: "A\nB 😺")).onlyWrite()
        #expect(written["id"] as? Int == 3)
        #expect(try adapter.disconnect().states == [.unknown])
        #expect(try adapter.disconnect().events.isEmpty)
        #expect(try adapter.read(#"{"id":3,"result":{"turn":{"id":"late","status":"completed","items":[]}}}"#).events.isEmpty)
    }

    @Test func limitsCumulativeIgnoredOutputWithinATurn() throws {
        var adapter = try Codex_0_180_0.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Codex_0_180_0.startReply)
        let padding = String(repeating: "x", count: 250_000)
        let line = Data(#"{"method":"item/commandExecution/outputDelta","params":{"delta":"\#(padding)"}}"#.utf8)
        for _ in 0..<32 {
            #expect(try adapter.receive(line).events.isEmpty)
        }
        #expect(throws: ChatError.limitExceeded) {
            for _ in 0..<3 { _ = try adapter.receive(line) }
        }
        #expect(try adapter.disconnect().states == [.unknown])
    }

    @Test func limitsFieldsAndMessageGrowth() throws {
        var adapter = try Codex_0_180_0.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Codex_0_180_0.startReply)
        _ = try adapter.read(Codex_0_180_0.itemStarted)
        let delta = String(repeating: "é", count: 40_000)
        let frame = Codex_0_180_0.delta(delta)
        #expect(try adapter.read(frame).events.count == 1)
        #expect(throws: ChatError.limitExceeded) { try adapter.read(frame) }
        #expect(throws: ChatError.limitExceeded) { try adapter.read(Codex_0_180_0.delta(String(repeating: "a", count: 131_073))) }
        #expect(throws: ChatError.malformedLine) { try adapter.read(Codex_0_180_0.delta(#"\u001b]52;bad"#)) }
        #expect(throws: ChatError.malformedLine) { try adapter.read(Codex_0_180_0.delta(#"\u202eabcd"#)) }
        #expect(try adapter.disconnect().messages.first?.text == delta)
    }
}
