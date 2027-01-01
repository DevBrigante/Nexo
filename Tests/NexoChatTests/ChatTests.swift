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
        let mention = try ChatMention(target: .chat(ChatMention.Chat(
            targetChatID: UUID(), targetWorkspaceID: workspace, throughSequence: 42, snapshotTitle: "Other sample"
        )), utf16Offset: 5)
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

    @Test func everySourceAndDestinationStateFollowsTheTransitionTable() throws {
        let allowed: [ChatTurn.State: Set<ChatTurn.State>] = [
            .submitted: [.accepted, .failed, .unknown],
            .accepted: [.running, .completed, .interrupted, .failed, .unknown],
            .running: [.completed, .interrupted, .failed, .unknown],
            .unknown: [.accepted, .running, .completed, .interrupted, .failed],
        ]
        for source in ChatTurn.State.allCases {
            var sourceTurn = sampleTurn()
            switch source {
            case .submitted: break
            case .unknown, .failed, .accepted: try sourceTurn.transition(to: source)
            case .running, .completed, .interrupted:
                try sourceTurn.transition(to: .accepted)
                try sourceTurn.transition(to: source)
            }
            for destination in ChatTurn.State.allCases {
                var turn = sourceTurn
                if allowed[source, default: []].contains(destination) {
                    try turn.transition(to: destination)
                    #expect(turn.state == destination)
                } else {
                    #expect(throws: ChatError.invalidTransition) { try turn.transition(to: destination) }
                    #expect(turn == sourceTurn)
                }
            }
        }
        var turn = sampleTurn()
        #expect(throws: ChatError.invalidTransition) { try turn.transition(to: .accepted, reason: .authentication) }
        try turn.transition(to: .unknown, reason: .processExited)
        #expect(turn.failureReason == .processExited)
        try turn.transition(to: .completed)
        #expect(turn.failureReason == nil)
    }

    @Test func recordPersistsChoicesAndDecodingDefaultsSafely() throws {
        let record = ChatRecord(
            id: sampleChat, workspaceID: UUID(), worktreePath: sampleFolder, provider: .codex,
            title: "User title", createdAt: Date(timeIntervalSince1970: 0), permissionMode: .acceptEdits,
            providerAccountId: "account-1", modelId: "model-1", reasoningEffort: "high", isTitleManual: true
        )
        try roundTrip(record)
        let data = try JSONEncoder().encode(record)
        var fields = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields.removeValue(forKey: "permissionMode")
        fields.removeValue(forKey: "isTitleManual")
        let legacy = try JSONDecoder().decode(ChatRecord.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(legacy.permissionMode == .ask)
        #expect(!legacy.isTitleManual)
        fields["permissionMode"] = "unrecognized"
        #expect(try JSONDecoder().decode(ChatRecord.self, from: JSONSerialization.data(withJSONObject: fields)).permissionMode == .ask)
        fields["permissionMode"] = "fullAccess"
        #expect(try JSONDecoder().decode(ChatRecord.self, from: JSONSerialization.data(withJSONObject: fields)).permissionMode == .fullAccess)
    }

    @Test func mentionRejectsNegativeOffsetsAndRequiresCharacterBoundaries() throws {
        func mention(_ offset: Int) throws -> ChatMention {
            try ChatMention(target: .chat(ChatMention.Chat(
                targetChatID: sampleChat, targetWorkspaceID: UUID(), throughSequence: 0, snapshotTitle: "Sample"
            )), utf16Offset: offset)
        }
        let text = "e\u{0301}😺"
        #expect(throws: ChatError.invalidMention) { try mention(-1) }
        #expect(try mention(0).isValid(in: text))
        #expect(try !mention(1).isValid(in: text))
        #expect(try mention(2).isValid(in: text))
        #expect(try !mention(3).isValid(in: text))
        #expect(try mention(4).isValid(in: text))
        #expect(try !mention(5).isValid(in: text))
        let encoded = try JSONEncoder().encode(mention(0))
        var decoded = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        decoded["utf16Offset"] = -1
        #expect(throws: ChatError.invalidMention) {
            try JSONDecoder().decode(ChatMention.self, from: JSONSerialization.data(withJSONObject: decoded))
        }
    }

    @Test func rejectsDeeplyNestedJSONAndAcceptsTheNextFrame() throws {
        var adapter = try Codex_0_180_0.ready()
        let nested = String(repeating: "[", count: 2_000) + "0" + String(repeating: "]", count: 2_000)
        #expect(throws: ChatError.limitExceeded) {
            try adapter.read(#"{"method":"ignored","params":{"payload":\#(nested)}}"#)
        }
        #expect(try adapter.apply(.send(turn: sampleTurn(), text: "Hello")).states == [.submitted])
        #expect(try adapter.read(Codex_0_180_0.startReply).states == [.accepted, .running])
    }

    @Test func permissionDetailsDefaultToIncompleteWhenConstructedOrDecoded() throws {
        #expect(ChatPermissionRequest.Details().isIncomplete)
        let decoded = try JSONDecoder().decode(ChatPermissionRequest.Details.self, from: Data("{}".utf8))
        #expect(decoded.isIncomplete)
    }

    @Test func permissionPreviewIsBoundedAndShowsDirectionalControls() throws {
        let details = ChatPermissionRequest.Details(
            command: "say \u{200F}hello\n" + String(repeating: "a", count: 20_000),
            changeSummary: "Two lines\nchanged", workingDirectory: sampleFolder
        )
        #expect(details.command?.hasPrefix(#"say \u200Fhello"#) == true)
        #expect(details.command?.utf8.count == 16 << 10)
        #expect(details.changeSummary == "Two lines\nchanged")
        #expect(details.workingDirectory == sampleFolder)
        #expect(details.isIncomplete)
        try roundTrip(details)
        let long = String(repeating: "x", count: 20_000)
        let stored = try JSONEncoder().encode(["command": long])
        let decoded = try JSONDecoder().decode(ChatPermissionRequest.Details.self, from: stored)
        #expect(decoded.command?.utf8.count == 16 << 10)
        #expect(decoded.isIncomplete)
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
        #expect(try adapter.receive(Data(repeating: 32, count: ChatAdapter.maximumLineBytes + 1)).events == [.oversizedLineDiscarded])
        let initReply = try adapter.read(#"{"id":1,"result":{"userAgent":"example"}}"# + "\r\n")
        #expect(initReply.writes.count == 2)
    }

    @Test func outgoingOversizeIsAtomicAndConnectionLossLeavesUncertainty() throws {
        var adapter = try Codex_0_180_0.ready()
        let turn = sampleTurn()
        #expect(throws: ChatError.limitExceeded) {
            try adapter.apply(.send(turn: turn, text: String(repeating: "x", count: 131_073)))
        }
        let written = try adapter.apply(.send(turn: turn, text: "A\nB 😺")).onlyWrite()
        #expect(written["id"] as? Int == 3)
        #expect(try adapter.disconnect().states == [.unknown])
        #expect(try adapter.disconnect().events.isEmpty)
        #expect(try adapter.read(#"{"id":3,"result":{"turn":{"id":"late","status":"completed","items":[]}}}"#).events.isEmpty)
    }

    @Test func ignoresLargeCommandOutputAndKeepsReadingAfterAnOversizedLine() throws {
        var adapter = try Codex_0_180_0.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Codex_0_180_0.startReply)
        let padding = String(repeating: "x", count: 600_000)
        let line = Data(#"{"method":"item/commandExecution/outputDelta","params":{"delta":"\#(padding)"}}"#.utf8)
        for _ in 0..<15 {
            #expect(try adapter.receive(line).events.isEmpty)
        }
        let oversized = Data(repeating: 97, count: ChatAdapter.maximumLineBytes + 1)
        #expect(try adapter.receive(oversized).events == [.oversizedLineDiscarded])
        #expect(try adapter.read(Codex_0_180_0.completed()).states == [.completed])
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
        _ = try adapter.read(Codex_0_180_0.delta(#"\u200eمرحبا\u200f שלום\u202e world"#))
        #expect(try adapter.disconnect().messages.first?.text == delta + "مرحبا שלום world")
    }
}
