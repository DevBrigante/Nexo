import Foundation
@testable import NexoChat
import Testing

/// Synthetic frames in the shape that was seen with each CLI.
@Suite struct ChatContextTests {
    private static let account = "sample-account"
    private let desired = ChatSelection(modelID: "sample-model", effort: "low")
    private let operation = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!

    private static func adapter(
        _ provider: ChatProvider, usage: Bool = true, threshold: Bool = false, marks: Bool = true, compaction: Bool = true, auto: Bool = false
    ) -> ChatAdapter {
        let evidence = ChatControlEvidence(
            provider: provider, version: "1.0.0", accountID: account, interrupt: true, permissionReplies: true, permissionModes: [.ask],
            modelSelection: true, effortSelection: true, contextUsage: usage, contextThreshold: threshold, compactionMarks: marks,
            compaction: compaction, autoCompactControl: auto
        )
        return ChatAdapter(chatID: sampleChat, provider: provider, version: "1.0.0", accountID: account, evidence: evidence)
    }

    private func codex(_ made: ChatAdapter = adapter(.codex)) throws -> ChatAdapter {
        var adapter = made
        _ = try adapter.apply(.applySelection(desired))
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        _ = try adapter.read(#"{"id":1,"result":{"userAgent":"codex/1.0.0"}}"#)
        _ = try adapter.read(#"{"id":2,"result":{"thread":{"id":"thread-1"},"approvalPolicy":"untrusted","approvalsReviewer":"user","cwd":"\#(sampleFolder)","model":"sample-model","reasoningEffort":"low","sandbox":{"type":"readOnly"}}}"#)
        #expect(adapter.confirmedSelection == desired)
        return adapter
    }

    private func claude(_ made: ChatAdapter = adapter(.claudeCode)) throws -> ChatAdapter {
        var adapter = made
        _ = try adapter.apply(.applySelection(desired))
        var exchange = try adapter.apply(.open(cwd: sampleFolder, sessionID: claudeSession, resume: true))
        for payload in ["{}", "{}", #"{"applied":{"permissionMode":"default","model":"sample-model","effort":"low"}}"#] {
            exchange = try adapter.read(reply(to: exchange, payload))
        }
        #expect(adapter.confirmedSelection == desired)
        return adapter
    }

    private func acp(_ made: ChatAdapter = adapter(.antigravity)) throws -> ChatAdapter {
        var adapter = made
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        _ = try adapter.read(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}"#)
        let mode = #"{"id":"mode","category":"mode","type":"select","currentValue":"default","options":[{"value":"default"}]}"#
        _ = try adapter.read(#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1","configOptions":[\#(mode)]}}"#)
        _ = try adapter.apply(.applySelection(ChatSelection()))
        return adapter
    }

    private func reply(to exchange: ChatExchange, _ payload: String, subtype: String = "success") throws -> String {
        let id = try #require(try exchange.onlyWrite()["request_id"] as? String)
        return #"{"type":"control_response","response":{"subtype":"\#(subtype)","request_id":"\#(id)","response":\#(payload)}}"#
    }

    private func tokens(_ last: String, window: String = "200000", thread: String = "thread-1", turn: String = "t-1") -> String {
        #"{"method":"thread/tokenUsage/updated","params":{"threadId":"\#(thread)","turnId":"\#(turn)","tokenUsage":{"total":{"totalTokens":9000000},"last":{"totalTokens":\#(last)},"modelContextWindow":\#(window)}}}"#
    }

    private func item(_ method: String, _ id: String = "compact-1", turn: String = "t-1") -> String {
        #"{"method":"item/\#(method)","params":{"threadId":"thread-1","turnId":"\#(turn)","item":{"type":"contextCompaction","id":"\#(id)"}}}"#
    }

    private func started(_ turn: String) -> String {
        #"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"\#(turn)","status":"inProgress","items":[]}}}"#
    }

    private func acpUpdate(_ update: String, session: String = "agy-1") -> String {
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(session)","update":\#(update)}}"#
    }

    private let claudeInit = #"{"type":"system","subtype":"init","session_id":"\#(claudeSession)"}"#

    private func boundary(_ id: String = "b-1", trigger: String = "auto", session: String = claudeSession, _ rest: String = "") -> String {
        #"{"type":"system","subtype":"compact_boundary","session_id":"\#(session)","uuid":"\#(id)","compact_metadata":{"trigger":"\#(trigger)","pre_tokens":150000}\#(rest)}"#
    }

    private func result(_ id: String = "r-1", _ rest: String = #""subtype":"success","is_error":false"#) -> String {
        #"{"type":"result","session_id":"\#(claudeSession)","uuid":"\#(id)",\#(rest)}"#
    }

    private func claudeTurn(_ adapter: inout ChatAdapter) throws {
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(claudeInit)
        _ = try adapter.read(#"{"type":"user","session_id":"\#(claudeSession)","uuid":"\#(sampleMessage.uuidString.lowercased())","isReplay":true,"message":{"role":"user","content":""}}"#)
    }

    // MARK: Usage

    @Test func onlyAPartOfAWindowIsAMeasure() {
        func usage(_ used: Int, _ total: Int, _ threshold: Int? = nil) -> ChatContextUsage? {
            ChatContextUsage(sessionID: "s", reading: 1, used: used, total: total, threshold: threshold)
        }
        #expect(usage(1, 1) != nil && usage(50, 200)?.threshold == nil)
        for (used, total) in [(0, 200), (-1, 200), (201, 200), (10, 0), (10, -5), (10, .max)] { #expect(usage(used, total) == nil) }
        // A mark that makes no sense takes only itself away.
        for threshold in [0, -1, 201] { #expect(usage(50, 200, threshold) == usage(50, 200)) }
        #expect(usage(50, 200, 180)?.threshold == 180)
    }

    @Test func codexReadsTheLastCallAndNeverTheSum() throws {
        var adapter = try codex()
        #expect(adapter.capabilities.contextUsage)
        #expect(try adapter.read(tokens("51000")).usages == [ChatContextUsage(sessionID: "thread-1", reading: 1, used: 51_000, total: 200_000)])
        // The same one again says nothing.
        #expect(try adapter.read(tokens("51000")).usages.isEmpty)
        #expect(try adapter.read(tokens("52000")).usages.map(\.reading) == [2])
        for bad in ["0", "-3", "200001", "1.5", "true", "\"60000\"", "null", "99999999999999999999"] {
            #expect(try adapter.read(tokens(bad)).events.isEmpty, "\(bad)")
        }
        for window in ["0", "-1", "null", "\"200000\""] { #expect(try adapter.read(tokens("60000", window: window)).events.isEmpty) }
        #expect(try adapter.read(tokens("60000", thread: "other")).events.isEmpty)
        #expect(try adapter.read(#"{"method":"thread/tokenUsage/updated","params":{"threadId":"thread-1","turnId":"t-1","tokenUsage":{"total":{"totalTokens":60000},"modelContextWindow":200000}}}"#).events.isEmpty)
    }

    @Test func aLateMeasureOfAnotherTurnIsNotOfThisOne() throws {
        var adapter = try codex()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Codex_0_180_0.startReply)
        #expect(try adapter.read(tokens("40000", turn: "older")).usages.isEmpty)
        #expect(try adapter.read(tokens("41000")).usages.map(\.used) == [41_000])
        _ = try adapter.read(Codex_0_180_0.completed())
        _ = try adapter.apply(.send(turn: sampleTurn(messageID: UUID()), text: "Again"))
        #expect(try adapter.read(tokens("42000")).usages.isEmpty)
    }

    @Test func claudeIsAskedAfterTheTurn() throws {
        var adapter = try claude()
        try claudeTurn(&adapter)
        #expect(!adapter.isReadingContext)
        let end = try adapter.read(result())
        #expect(end.states.last == .completed && adapter.isReadingContext)
        #expect((try end.onlyWrite()["request"] as? [String: String]) == ["subtype": "get_context_usage"])
        let usage = #"{"totalTokens":61234,"maxTokens":200000,"rawMaxTokens":1000000,"model":"sample-model","isAutoCompactEnabled":true,"autoCompactThreshold":160000,"apiUsage":{"input_tokens":900000}}"#
        let read = try adapter.read(try reply(to: end, usage))
        // Nothing proved that the mark is right in this version.
        #expect(read.usages == [ChatContextUsage(sessionID: claudeSession, reading: 1, used: 61_234, total: 200_000)])
        #expect(!adapter.isReadingContext)
        #expect(try adapter.read(try reply(to: end, usage)).events.isEmpty)
    }

    @Test(arguments: [
        (#""model":"sample-model","isAutoCompactEnabled":true"#, 160_000), (#""model":"other","isAutoCompactEnabled":true"#, nil),
        (#""model":"sample-model","isAutoCompactEnabled":false"#, nil), (#""model":"sample-model""#, nil),
    ] as [(String, Int?)])
    func theMarkIsOfThisModelAndOnlyWhileItIsInUse(_ fields: String, _ threshold: Int?) throws {
        var adapter = try claude(Self.adapter(.claudeCode, threshold: true))
        try claudeTurn(&adapter)
        let end = try adapter.read(result())
        let read = try adapter.read(try reply(to: end, #"{"totalTokens":1000,"maxTokens":200000,"autoCompactThreshold":160000,\#(fields)}"#))
        #expect(read.usages.map(\.threshold) == [threshold])
    }

    @Test func claudeThatDoesNotTellLeavesNoMeasure() throws {
        for (payload, subtype) in [("{}", "error"), (#"{"totalTokens":0,"maxTokens":200000}"#, "success"), (#"{"totalTokens":5}"#, "success"), ("null", "success")] {
            var adapter = try claude()
            try claudeTurn(&adapter)
            let end = try adapter.read(result())
            #expect(try adapter.read(try reply(to: end, payload, subtype: subtype)).events.isEmpty)
            #expect(!adapter.isReadingContext)
        }
    }

    @Test func antigravityTellsWhatItUsesOfTheWindow() throws {
        var adapter = try acp()
        #expect(try adapter.read(acpUpdate(#"{"sessionUpdate":"usage_update","used":5000,"size":100000,"cost":{"amount":3}}"#)).usages.map(\.used) == [5000])
        #expect(try adapter.read(acpUpdate(#"{"sessionUpdate":"usage_update","used":6000,"size":100000}"#, session: "other")).events.isEmpty)
        for bad in [#""used":0,"size":100000"#, #""used":100001,"size":100000"#, #""used":7000"#, #""size":100000"#] {
            #expect(try adapter.read(acpUpdate(#"{"sessionUpdate":"usage_update",\#(bad)}"#)).events.isEmpty)
        }
    }

    @Test func withoutProofNothingIsReadAskedOrDone() throws {
        var codex = try codex(Self.adapter(.codex, usage: false, marks: false, compaction: false))
        #expect(!codex.capabilities.contextUsage && !codex.capabilities.compaction && !codex.capabilities.autoCompactControl)
        #expect(try codex.read(tokens("51000")).events.isEmpty)
        #expect(throws: ChatError.unsupported) { try codex.apply(.compact(id: operation)) }
        #expect(codex.contextEnvironment(autoCompact: false).isEmpty)
        _ = try codex.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try codex.read(Codex_0_180_0.startReply)
        #expect(try codex.read(item("completed")).events.isEmpty)

        var claude = try claude(Self.adapter(.claudeCode, usage: false, marks: false, compaction: false))
        try claudeTurn(&claude)
        #expect(try claude.read(boundary()).events.isEmpty)
        #expect(try claude.read(result()).writes.isEmpty)
        #expect(!claude.isReadingContext)
    }

    @Test func keepingEverythingIsOnlyOfTheProcess() {
        #expect(Self.adapter(.claudeCode, auto: true).contextEnvironment(autoCompact: false) == ["DISABLE_AUTO_COMPACT": "1"])
        #expect(Self.adapter(.claudeCode, auto: true).contextEnvironment(autoCompact: true).isEmpty)
        #expect(Self.adapter(.claudeCode).contextEnvironment(autoCompact: false).isEmpty)
        // Nobody found a way for these.
        for provider in [ChatProvider.codex, .antigravity] {
            #expect(!Self.adapter(provider, auto: true).capabilities.autoCompactControl)
            #expect(Self.adapter(provider, auto: true).contextEnvironment(autoCompact: false).isEmpty)
        }
    }

    // MARK: Compaction

    @Test func codexCompactsBetweenTurns() throws {
        var adapter = try codex()
        _ = try adapter.read(tokens("150000"))
        let asked = try adapter.apply(.compact(id: operation))
        #expect(try asked.onlyWrite()["method"] as? String == "thread/compact/start")
        #expect(asked.compactions == [ChatCompaction(id: operation, origin: .manual)])
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.send(turn: sampleTurn(), text: "Hello")) }
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.compact(id: UUID())) }
        #expect(try adapter.read(#"{"id":3,"result":{}}"#).events.isEmpty)
        for line in [started("c-1"), item("started", turn: "c-1"), tokens("3000", turn: "c-1"), item("completed", turn: "c-1")] {
            #expect(try adapter.read(line).events.isEmpty)
        }
        // Of another turn.
        #expect(try adapter.read(Codex_0_180_0.completed(turn: "other")).events.isEmpty)
        #expect(try adapter.read(Codex_0_180_0.completed(turn: "c-1")).compactions == [ChatCompaction(id: operation, origin: .manual, state: .completed)])
        #expect(try adapter.read(Codex_0_180_0.completed(turn: "c-1")).events.isEmpty)
        // The same number as before is a new measure now.
        #expect(try adapter.read(tokens("150000")).usages.count == 1)
        #expect(try adapter.apply(.send(turn: sampleTurn(), text: "Hello")).states == [.submitted])
    }

    @Test(arguments: [("contextWindowExceeded", ChatTurn.FailureReason.contextFull), ("usageLimitExceeded", .quota), ("rateLimitExceeded", .limit)])
    func aCompactionThatFailsSaysWhich(_ error: String, _ reason: ChatTurn.FailureReason) throws {
        let expected = ChatCompaction(id: operation, origin: .manual, state: .failed, failureReason: reason)
        var refused = try codex()
        _ = try refused.apply(.compact(id: operation))
        #expect(try refused.read(#"{"id":3,"error":{"code":-32603,"data":{"codexErrorInfo":"\#(error)"}}}"#).compactions == [expected])
        var failed = try codex()
        _ = try failed.apply(.compact(id: operation))
        _ = try failed.read(#"{"id":3,"result":{}}"#)
        _ = try failed.read(started("c-1"))
        let end = #"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"c-1","items":[],"status":"failed","error":{"codexErrorInfo":"\#(error)"}}}}"#
        #expect(try failed.read(end).compactions == [expected])
    }

    @Test func aCompactionThatSaysOnlyItsEndIsOver() throws {
        var adapter = try codex()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Codex_0_180_0.startReply)
        _ = try adapter.read(Codex_0_180_0.completed())
        _ = try adapter.apply(.compact(id: operation))
        // Of the turn before, and of another thread.
        let end = #"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"c-1","items":[],"status":"failed","error":{"codexErrorInfo":"contextWindowExceeded"}}}}"#
        #expect(try adapter.read(Codex_0_180_0.completed()).events.isEmpty)
        #expect(try adapter.read(end.replacing("thread-1", with: "other")).events.isEmpty)
        #expect(try adapter.read(end).compactions == [
            ChatCompaction(id: operation, origin: .manual, state: .failed, failureReason: .contextFull),
        ])
        #expect(try adapter.read(end).events.isEmpty)
        #expect(try adapter.apply(.send(turn: sampleTurn(messageID: UUID()), text: "Again")).states == [.submitted])
    }

    @Test func codexCompactsByItselfInTheMiddleOfATurn() throws {
        var adapter = try codex()
        let turn = sampleTurn()
        _ = try adapter.apply(.send(turn: turn, text: "Hello"))
        // Before the answer that binds the turn.
        #expect(try adapter.read(item("started")).events.isEmpty)
        let start = try adapter.read(Codex_0_180_0.startReply).compactions
        #expect(start.map(\.state) == [.running] && start.first?.origin == .automatic && start.first?.turnID == turn.id)
        #expect(try adapter.read(tokens("3000")).usages.isEmpty)
        let end = try adapter.read(item("completed")).compactions
        #expect(end.map(\.state) == [.completed] && end.first?.id == start.first?.id)
        #expect(try adapter.read(item("completed")).events.isEmpty && adapter.read(item("started")).events.isEmpty)
        // Another one, without its end.
        #expect(try adapter.read(item("started", "compact-2")).compactions.map(\.state) == [.running])
        #expect(try adapter.read(Codex_0_180_0.completed()).compactions.map(\.state) == [.unknown])
    }

    @Test func claudeCompactsOnlyWhenItSaysSo() throws {
        var adapter = try claude()
        let asked = try adapter.apply(.compact(id: operation)), frame = try asked.onlyWrite()
        #expect(frame["uuid"] as? String == operation.uuidString.lowercased())
        #expect(((frame["message"] as? [String: Any])?["content"] as? [[String: String]])?.first?["text"] == "/compact")
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.send(turn: sampleTurn(), text: "Hello")) }
        _ = try adapter.read(claudeInit)
        #expect(try adapter.read(#"{"type":"system","subtype":"status","session_id":"\#(claudeSession)","status":"compacting"}"#).events.isEmpty)
        #expect(try adapter.read(boundary(trigger: "manual", session: "other")).events.isEmpty)
        // It may still be writing its own file.
        #expect(try adapter.read(boundary(trigger: "manual")).events.isEmpty)
        let end = try adapter.read(result())
        #expect(end.compactions == [ChatCompaction(id: operation, origin: .manual, state: .completed, before: 150_000)])
        #expect(try adapter.read(try reply(to: end, #"{"totalTokens":9000,"maxTokens":200000}"#)).usages.map(\.used) == [9000])
        // One thing for each process.
        #expect(throws: ChatError.unsupported) { try adapter.apply(.send(turn: sampleTurn(), text: "Hello")) }

        var short = try claude()
        _ = try short.apply(.compact(id: operation))
        _ = try short.read(claudeInit)
        #expect(try short.read(result()).compactions.map(\.state) == [.failed])
    }

    @Test func claudeCompactsByItselfAndASubagentIsAnotherWindow() throws {
        var adapter = try claude()
        #expect(try adapter.read(boundary()).events.isEmpty)
        try claudeTurn(&adapter)
        #expect(try adapter.read(boundary("b-0", #","parent_tool_use_id":"task-1""#)).events.isEmpty)
        let start = try adapter.read(#"{"type":"system","subtype":"status","session_id":"\#(claudeSession)","status":"compacting"}"#).compactions
        let end = try adapter.read(boundary()).compactions
        #expect(start.map(\.state) == [.running] && end.map(\.state) == [.completed] && start.first?.id == end.first?.id)
        #expect(end.first?.origin == .automatic && end.first?.before == 150_000 && end.first?.after == nil)
        #expect(try adapter.read(boundary()).events.isEmpty)
        // One whose start nobody said.
        #expect(try adapter.read(boundary("b-2")).compactions.map(\.state) == [.completed])
    }

    @Test func antigravityCompactsOnlyWhenItOffersTo() throws {
        var adapter = try acp()
        #expect(!adapter.capabilities.compaction)
        #expect(throws: ChatError.unsupported) { try adapter.apply(.compact(id: operation)) }
        let offer = acpUpdate(#"{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"usage"},{"name":"compact"}]}"#)
        #expect(try adapter.read(offer).events == [.capabilitiesChanged(adapter.capabilities)])
        #expect(adapter.capabilities.compaction)
        #expect(try adapter.apply(.compact(id: operation)).onlyWrite()["method"] as? String == "session/prompt")
        #expect(try adapter.read(acpUpdate(#"{"sessionUpdate":"usage_update","used":5000,"size":100000}"#)).events.isEmpty)
        #expect(try adapter.read(acpUpdate(#"{"sessionUpdate":"compaction_update","compactionId":"k-1","status":"completed"}"#)).events.isEmpty)
        #expect(try adapter.read(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}"#).compactions.map(\.state) == [.completed])

        var silent = try acp()
        _ = try silent.read(offer)
        _ = try silent.apply(.compact(id: operation))
        #expect(try silent.read(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"max_tokens"}}"#).compactions.first?.failureReason == .limit)
    }

    @Test func aCLIThatEndsInTheMiddleLeavesADoubt() throws {
        var adapter = try claude()
        _ = try adapter.apply(.compact(id: operation))
        _ = try adapter.read(claudeInit)
        _ = try adapter.read(boundary(trigger: "manual"))
        #expect(try adapter.disconnect().compactions.map(\.state) == [.unknown])
        #expect(try adapter.disconnect().events.isEmpty)
    }

    // MARK: Full, spent and limited

    @Test func fullSpentAndLimitedAreThreeThings() throws {
        func reason(_ fields: String) throws -> ChatTurn.FailureReason? {
            var adapter = try claude()
            try claudeTurn(&adapter)
            return try adapter.read(result("r", fields)).turns.last?.failureReason
        }
        #expect(try reason(#""subtype":"success","is_error":true,"terminal_reason":"prompt_too_long""#) == .contextFull)
        #expect(try reason(#""subtype":"context_window_exceeded","is_error":true"#) == .contextFull)
        #expect(try reason(#""subtype":"usage_limit","is_error":true"#) == .quota)
        #expect(try reason(#""subtype":"error_max_turns","is_error":true"#) == .limit)
        #expect(try reason(#""subtype":"success","is_error":true,"terminal_reason":"model_error""#) == .other)
        // Too long an answer does not say that the window is full.
        var adapter = try acp()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        #expect(try adapter.read(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"max_tokens"}}"#).turns.last?.failureReason == .limit)
    }

    // MARK: Conversation

    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    private func conversation() throws -> (ChatConversation, ChatTurn) {
        var chat = ChatConversation(record: ChatRecord(
            id: sampleChat, workspaceID: UUID(), worktreePath: sampleFolder, provider: .codex, title: "Sample", createdAt: at(0)
        ))
        var turn = try chat.send(ChatDraft(chatID: sampleChat, text: "Hello", updatedAt: at(1)), at: at(1)) { _ in nil }
        try turn.transition(to: .accepted)
        try chat.apply(.turnChanged(turn), at: at(2))
        try turn.transition(to: .completed)
        try chat.apply(.turnChanged(turn), at: at(3))
        return (chat, turn)
    }

    @Test func aMarkIsKeptApartFromTheTurns() throws {
        var (chat, turn) = try conversation()
        let turns = chat.turns
        chat.unsavedTurns = []
        #expect(try !chat.apply(.compactionUpdated(ChatCompaction(id: operation, origin: .manual)), at: at(4)))
        for state in [ChatCompaction.State.failed, .unknown] {
            #expect(try !chat.apply(.compactionUpdated(ChatCompaction(id: operation, origin: .manual, state: state)), at: at(4)))
        }
        let mark = ChatCompaction(id: operation, turnID: turn.id, origin: .manual, state: .completed, before: 150_000, after: 9000)
        #expect(try chat.apply(.compactionUpdated(mark), at: at(5)))
        #expect(try !chat.apply(.compactionUpdated(mark), at: at(6)))
        #expect(chat.compactions.map(\.compaction) == [mark] && chat.compactions.first?.sequence == 2 && chat.lastSequence == 2)
        #expect(chat.turns == turns && chat.unsavedTurns.isEmpty && chat.entries().count == 1)
        #expect(chat.record.updatedAt == at(5))
        #expect(try !chat.apply(.contextUsageUpdated(try #require(ChatContextUsage(sessionID: "s", reading: 1, used: 1, total: 2))), at: at(7)))
        #expect(throws: ChatError.invalidAction) {
            try chat.apply(.compactionUpdated(ChatCompaction(origin: .manual, state: .completed, before: -1)), at: at(7))
        }
        #expect(throws: ChatError.invalidAction) {
            try chat.apply(.compactionUpdated(ChatCompaction(turnID: UUID(), origin: .manual, state: .completed)), at: at(7))
        }

        let saved = try JSONDecoder().decode([ChatConversation.CompactionMark].self, from: JSONEncoder().encode(chat.compactions))
        #expect(saved == chat.compactions && ChatConversation.areValid(saved, through: 2))
        let zero = ChatConversation.CompactionMark(sequence: 0, at: at(5), compaction: mark)
        #expect(!ChatConversation.areValid([zero], through: 2))
        #expect(!ChatConversation.areValid(saved, through: 1) && !ChatConversation.areValid(saved + saved, through: 2))
        let again = ChatConversation(record: chat.record, turns: turns, lastSequence: 1, origin: .saved(UUID()), compactions: saved)
        #expect(again.compactions == saved && again.lastSequence == 2)
    }

    @Test func whatComesBackGoesBeforeWhatIsInTheField() throws {
        let path = try ChatPath("Sources", kind: .folder)
        let old = ChatDraft(chatID: sampleChat, text: "See 🙂", mentions: [.init(target: .path(path), utf16Offset: 6)], updatedAt: at(1))
        #expect(old.followed(by: nil) == old && old.followed(by: ChatDraft(chatID: sampleChat, text: "", updatedAt: at(2))) == old)
        let joined = old.followed(by: ChatDraft(chatID: sampleChat, text: "and é", mentions: old.mentions.map { .init(id: $0.id, target: $0.target, utf16Offset: 5) }, updatedAt: at(2)))
        #expect(joined.id == old.id && joined.text == "See 🙂\n\nand é" && joined.isValid)
        #expect(joined.mentions.map(\.utf16Offset) == [6, 13])
    }
}

private extension ChatExchange {
    var usages: [ChatContextUsage] { events.compactMap { if case .contextUsageUpdated(let usage) = $0 { usage } else { nil } } }
    var compactions: [ChatCompaction] { events.compactMap { if case .compactionUpdated(let compaction) = $0 { compaction } else { nil } } }
}
