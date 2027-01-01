import Foundation
import NexoChat
import Testing

@Suite struct ChatControlTests {
    private let account = "sample-account"
    private let desired = ChatSelection(modelID: "sample-model", effort: "low")
    private let codexVersion = "0.180.0"

    private func controlled(_ provider: ChatProvider, version: String, proofVersion: String? = nil) -> ChatAdapter {
        let evidence = ChatControlEvidence(
            provider: provider, version: proofVersion ?? version, accountID: account, interrupt: true, permissionReplies: true,
            allowOnce: [.command, .fileEdit, .tool], permissionModes: [.ask, .acceptEdits, .fullAccess],
            modelSelection: true, effortSelection: true
        )
        return ChatAdapter(chatID: sampleChat, provider: provider, version: version, accountID: account, evidence: evidence)
    }

    private func codexOpening(
        _ adapter: inout ChatAdapter, selection: ChatSelection, fullAccessConfirmed: Bool = false, resume: Bool = false
    ) throws -> [String: Any] {
        _ = try adapter.apply(.applySelection(selection, fullAccessConfirmed: fullAccessConfirmed))
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: resume ? "thread-1" : nil, resume: resume))
        let reply = try adapter.read(#"{"id":1,"result":{"userAgent":"codex/0.180.0"}}"#)
        let frame = try #require(reply.writes.last)
        return try #require(try JSONSerialization.jsonObject(with: frame) as? [String: Any])
    }

    private func codexThread(approval: String = "untrusted", sandbox: String = #"{"type":"readOnly"}"#) -> String {
        #"{"id":2,"result":{"thread":{"id":"thread-1"},"approvalPolicy":"\#(approval)","approvalsReviewer":"user","cwd":"\#(sampleFolder)","model":"sample-model","reasoningEffort":"low","sandbox":\#(sandbox)}}"#
    }

    private func codexReady() throws -> ChatAdapter {
        var adapter = controlled(.codex, version: codexVersion)
        _ = try codexOpening(&adapter, selection: desired)
        #expect(try adapter.read(codexThread()).events.contains(.selectionConfirmed(desired)))
        return adapter
    }

    private func approval(_ id: Int, approvalID: String, fields: String) -> String {
        #"{"id":\#(id),"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"cmd-1","approvalId":"\#(approvalID)"\#(fields)}}"#
    }

    @Test func controlsRequireAnExactProofAndSafeAskMode() throws {
        var old = controlled(.codex, version: "0.170.0", proofVersion: codexVersion)
        #expect(!old.capabilities.interrupt)
        #expect(!old.capabilities.interactivePermissions)
        #expect(throws: ChatError.unsupported) { try old.apply(.applySelection(desired)) }
        #expect(throws: ChatError.unsupported) { try old.apply(.interrupt(turnID: UUID())) }
        #expect(throws: ChatError.unsupported) { try old.apply(.replyToPermission(turnID: UUID(), id: UUID(), optionID: "accept")) }
        #expect(throws: ChatError.unsupported) { try old.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false)) }

        var agy = controlled(.antigravity, version: "1.6.5")
        #expect(!agy.canOpenControlledSession)
        #expect(throws: ChatError.unsupported) { try agy.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false)) }

        let otherAccount = ChatControlEvidence(provider: .codex, version: codexVersion, accountID: "other",
                                               interrupt: true, permissionReplies: true, permissionModes: [.ask])
        let accountMismatch = ChatAdapter(chatID: sampleChat, provider: .codex, version: codexVersion,
                                          accountID: account, evidence: otherAccount)
        #expect(!accountMismatch.canOpenControlledSession)
        #expect(!accountMismatch.capabilities.interrupt)
    }

    @Test func codexSelectionConfirmsBeforePromptAndBlocksUnappliedReduction() throws {
        var adapter = controlled(.codex, version: codexVersion)
        let full = ChatSelection(modelID: desired.modelID, effort: desired.effort, permissionMode: .fullAccess)
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.applySelection(full)) }
        let opened = try codexOpening(&adapter, selection: full, fullAccessConfirmed: true, resume: true)
        #expect(opened["method"] as? String == "thread/resume")
        let params = try #require(opened["params"] as? [String: Any])
        #expect(params["sandbox"] as? String == "danger-full-access")
        #expect(params["approvalPolicy"] as? String == "never")
        #expect((params["config"] as? [String: String])?["model_reasoning_effort"] == "low")
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.send(turn: sampleTurn(), text: "hello")) }
        let response = try adapter.read(codexThread(approval: "never", sandbox: #"{"type":"dangerFullAccess"}"#))
        #expect(response.events.contains(.selectionConfirmed(full)))
        #expect(try adapter.apply(.applySelection(desired)).events == [.selectionRejected(desired)])
        #expect(adapter.confirmedSelection == nil)
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.send(turn: sampleTurn(), text: "hello")) }

        var edits = controlled(.codex, version: codexVersion)
        let selection = ChatSelection(modelID: desired.modelID, effort: desired.effort, permissionMode: .acceptEdits)
        _ = try codexOpening(&edits, selection: selection)
        let sandbox = #"{"type":"workspaceWrite","networkAccess":false,"writableRoots":[],"excludeTmpdirEnvVar":true,"excludeSlashTmp":true}"#
        #expect(try edits.read(codexThread(approval: "on-request", sandbox: sandbox)).events.contains(.selectionConfirmed(selection)))
        let request = try edits.apply(.send(turn: sampleTurn(), text: "hello")).onlyWrite()
        let turn = try #require(request["params"] as? [String: Any])
        #expect(turn["effort"] as? String == "low")
        #expect((turn["sandboxPolicy"] as? [String: Any])?["writableRoots"] as? [String] == [sampleFolder])

        var refused = controlled(.codex, version: codexVersion)
        _ = try codexOpening(&refused, selection: selection)
        let permissive = sandbox.replacingOccurrences(of: #""networkAccess":false"#, with: #""networkAccess":true"#)
        #expect(try refused.read(codexThread(approval: "on-request", sandbox: permissive)).events.contains(.selectionRejected(selection)))
        #expect(throws: ChatError.invalidAction) { try refused.apply(.send(turn: sampleTurn(), text: "hello")) }
    }

    @Test func codexStopsOnlyOnBoundTerminalAndCoalescesEarlyClick() throws {
        var adapter = try codexReady()
        let turn = sampleTurn()
        _ = try adapter.apply(.send(turn: turn, text: "hello"))
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.interrupt(turnID: UUID())) }
        #expect(try adapter.apply(.interrupt(turnID: turn.id)).writes.isEmpty)
        let interrupt = try adapter.read(Codex_0_180_0.startReply).onlyWrite()
        #expect(interrupt["method"] as? String == "turn/interrupt")
        #expect(interrupt["params"] as? [String: String] == ["threadId": "thread-1", "turnId": "t-1"])
        #expect(try adapter.read(#"{"id":4,"result":{}}"#).events.isEmpty)
        #expect(try adapter.apply(.interrupt(turnID: turn.id)).writes.isEmpty)
        #expect(try adapter.read(Codex_0_180_0.completed("interrupted", turn: "stale")).states.isEmpty)
        #expect(try adapter.read(Codex_0_180_0.completed("interrupted")).states == [.interrupted])
        #expect(try adapter.apply(.interrupt(turnID: turn.id)).events.isEmpty)

        var finished = try codexReady()
        _ = try finished.apply(.send(turn: turn, text: "hello"))
        _ = try finished.apply(.interrupt(turnID: turn.id))
        _ = try finished.read(Codex_0_180_0.completed())
        let end = try finished.read(Codex_0_180_0.startReply)
        #expect(end.states == [.accepted, .completed])
        #expect(end.writes.isEmpty)
        #expect(try finished.read(#"{"id":4,"result":{}}"#).events.isEmpty)

        var terminalInStart = try codexReady()
        _ = try terminalInStart.apply(.send(turn: turn, text: "hello"))
        _ = try terminalInStart.apply(.interrupt(turnID: turn.id))
        let start = Codex_0_180_0.startReply.replacingOccurrences(of: "inProgress", with: "interrupted")
        #expect(try terminalInStart.read(start).states == [.accepted])
        #expect(try terminalInStart.read(Codex_0_180_0.completed("interrupted")).states == [.interrupted])
    }

    @Test func twoCodexQuestionsKeepTheirOptionsAndIgnoreLateEvidence() throws {
        var adapter = try codexReady()
        let turn = sampleTurn()
        _ = try adapter.apply(.send(turn: turn, text: "hello"))
        _ = try adapter.read(Codex_0_180_0.startReply)
        let content = #","command":"echo fixture","cwd":"/workspace/example","commandActions":[{"type":"unknown","command":"echo fixture"}],"availableDecisions":["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["echo"]}},"cancel"]"#
        let first = try #require(try adapter.read(approval(7, approvalID: "first", fields: content)).permissions.first)
        let secondFrame = approval(8, approvalID: "second", fields: content)
        let second = try #require(try adapter.read(secondFrame).permissions.first)
        #expect(first.id != second.id)
        #expect(first.details.options.map(\.id) == ["accept", "cancel"])
        #expect(try adapter.read(approval(7, approvalID: "duplicate-id", fields: content)).events.isEmpty)
        #expect(throws: ChatError.invalidAction) {
            try adapter.apply(.replyToPermission(turnID: turn.id, id: first.id, optionID: "accept"))
        }
        #expect(throws: ChatError.invalidAction) {
            try adapter.apply(.replyToPermission(turnID: UUID(), id: second.id, optionID: "accept"))
        }
        #expect(throws: ChatError.invalidAction) {
            try adapter.apply(.replyToPermission(turnID: turn.id, id: second.id, optionID: "decline"))
        }
        let denial = try adapter.apply(.replyToPermission(turnID: turn.id, id: first.id, optionID: "cancel")).onlyWrite()
        #expect(denial["id"] as? Int == 7)
        #expect(denial["result"] as? [String: String] == ["decision": "cancel"])
        let allowed = try adapter.apply(.replyToPermission(turnID: turn.id, id: second.id, optionID: "accept")).onlyWrite()
        #expect(allowed["id"] as? Int == 8)
        #expect(allowed["result"] as? [String: String] == ["decision": "accept"])
        let onlyConsent = #","command":"echo fixture","cwd":"/workspace/example","availableDecisions":["accept"]"#
        let third = try #require(try adapter.read(approval(9, approvalID: "third", fields: onlyConsent)).permissions.first)
        #expect(third.details.options.map(\.id) == ["accept"])
        let consent = try adapter.apply(.replyToPermission(turnID: turn.id, id: third.id, optionID: "accept")).onlyWrite()
        #expect(consent["result"] as? [String: String] == ["decision": "accept"])
        let ack = #"{"method":"serverRequest/resolved","params":{"threadId":"thread-1","requestId":7}}"#
        #expect(try adapter.read(ack).events == [.permissionResolved(id: first.id, outcome: .confirmed)])
        let ended = try adapter.read(Codex_0_180_0.completed())
        #expect(ended.events.contains(.permissionResolved(id: second.id, outcome: .unconfirmed)))
        #expect(try adapter.read(ack.replacingOccurrences(of: "7", with: "8")).events.isEmpty)
        #expect(try adapter.read(secondFrame).events.isEmpty)
        #expect(throws: ChatError.invalidAction) {
            try adapter.apply(.replyToPermission(turnID: turn.id, id: second.id, optionID: "accept"))
        }
    }

    @Test func codexFileRequestUsesOnlyTheMatchingLiveItemAndFullDiff() throws {
        var adapter = try codexReady()
        let turn = sampleTurn()
        _ = try adapter.apply(.send(turn: turn, text: "hello"))
        let item = #"{"method":"item/started","params":{"threadId":"thread-1","turnId":"t-1","item":{"id":"edit-1","type":"fileChange","status":"inProgress","changes":[{"path":"sample.txt","diff":"+hello","kind":{"type":"add"}}]}}}"#
        let request = #"{"id":9,"method":"item/fileChange/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"edit-1"}}"#
        _ = try adapter.read(item)
        _ = try adapter.read(request)
        let bound = try adapter.read(Codex_0_180_0.startReply)
        let file = try #require(bound.permissions.first)
        #expect(file.activityID == bound.activities.first?.id)
        #expect(!file.details.isIncomplete)
        #expect(file.details.input?.contains("+hello") == true)
        let allowed = try adapter.apply(.replyToPermission(turnID: turn.id, id: file.id, optionID: "accept")).onlyWrite()
        #expect(allowed["result"] as? [String: String] == ["decision": "accept"])
        let longReason = String(repeating: "x", count: (16 << 10) + 1)
        let withCutReason = #"{"id":13,"method":"item/fileChange/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"edit-1","reason":"\#(longReason)"}}"#
        let incomplete = try #require(try adapter.read(withCutReason).permissions.first)
        #expect(incomplete.details.isIncomplete)
        #expect(incomplete.details.input?.contains("+hello") == true)
        #expect(!incomplete.details.options.contains { $0.kind == .allowOnce })
        #expect(throws: ChatError.invalidAction) {
            try adapter.apply(.replyToPermission(turnID: turn.id, id: incomplete.id, optionID: "accept"))
        }
        let declined = try adapter.apply(.replyToPermission(turnID: turn.id, id: incomplete.id, optionID: "decline")).onlyWrite()
        #expect(declined["result"] as? [String: String] == ["decision": "decline"])
        let withoutItem = request.replacingOccurrences(of: #""id":9"#, with: #""id":10"#)
            .replacingOccurrences(of: "edit-1", with: "missing")
        #expect(try adapter.read(withoutItem).permissions.first?.details.isIncomplete == true)
        let repeated = request.replacingOccurrences(of: #""id":9"#, with: #""id":11"#)
        let pending = try #require(try adapter.read(repeated).permissions.first)
        _ = try adapter.read(item.replacingOccurrences(of: "+hello", with: "+different"))
        #expect(throws: ChatError.invalidAction) {
            try adapter.apply(.replyToPermission(turnID: turn.id, id: pending.id, optionID: "accept"))
        }
        let network = #","command":"echo fixture","cwd":"/workspace/example","networkApprovalContext":{"host":"example.invalid"}"#
        let requestWithNetwork = try #require(try adapter.read(approval(12, approvalID: "network", fields: network)).permissions.first)
        #expect(requestWithNetwork.details.isIncomplete)
        #expect(!requestWithNetwork.details.options.contains { $0.kind == .allowOnce })
    }

    private func claudeReply(to exchange: ChatExchange, payload: String = "{}") throws -> String {
        let frame = try exchange.onlyWrite()
        let id = try #require(frame["request_id"] as? String)
        return #"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":\#(payload)}}"#
    }

    private func claudeReady(_ turn: ChatTurn) throws -> ChatAdapter {
        var adapter = controlled(.claudeCode, version: "2.1.358")
        _ = try adapter.apply(.applySelection(desired))
        #expect(adapter.claudeSelectionArguments == [
            "--permission-mode", "default", "--permission-prompt-tool", "stdio", "--model", "sample-model", "--effort", "low",
        ])
        let open = try adapter.apply(.open(cwd: sampleFolder, sessionID: claudeSession, resume: false))
        let model = try adapter.read(claudeReply(to: open))
        #expect((try model.onlyWrite()["request"] as? [String: String])?["subtype"] == "set_model")
        let settings = try adapter.read(claudeReply(to: model))
        #expect((try settings.onlyWrite()["request"] as? [String: String])?["subtype"] == "get_settings")
        let payload = #"{"applied":{"permissionMode":"default","model":"sample-model","effort":"low"}}"#
        #expect(try adapter.read(claudeReply(to: settings, payload: payload)).events == [.selectionConfirmed(desired)])
        _ = try adapter.apply(.send(turn: turn, text: "hello"))
        _ = try adapter.read(#"{"type":"system","subtype":"init","session_id":"\#(claudeSession)"}"#)
        _ = try adapter.read(#"{"type":"user","session_id":"\#(claudeSession)","isReplay":true,"uuid":"\#(turn.userMessageID.uuidString.lowercased())","message":{"role":"user","content":"hello"}}"#)
        return adapter
    }

    @Test func claudePreservesEveryMCPArgumentAndNeverPermitsACutRequest() throws {
        let turn = sampleTurn()
        var adapter = try claudeReady(turn)
        let call = #"{"type":"control_request","request_id":"mcp-1","request":{"subtype":"can_use_tool","tool_name":"mcp__echo__write","input":{"nested":{"sample":[1,"marker",null]},"message":"hello"}}}"#
        let permission = try #require(try adapter.read(call).permissions.first)
        #expect(!permission.details.isIncomplete)
        #expect(permission.details.input == #"{"message":"hello","nested":{"sample":[1,"marker",null]}}"#)
        let write = try adapter.apply(.replyToPermission(turnID: turn.id, id: permission.id, optionID: "allow")).onlyWrite()
        let reply = try #require((write["response"] as? [String: Any])?["response"] as? [String: Any])
        #expect(reply["behavior"] as? String == "allow")
        let args = try #require(reply["updatedInput"] as? [String: Any])
        #expect(args["message"] as? String == "hello")
        #expect((args["nested"] as? [String: [Any]])?["sample"]?.count == 3)
        #expect(try adapter.read(#"{"type":"control_response","response":{"subtype":"success","request_id":"mcp-1"}}"#).events.isEmpty)

        let long = call.replacingOccurrences(of: "mcp-1", with: "mcp-2")
            .replacingOccurrences(of: #""hello""#, with: "\"" + String(repeating: "x", count: 20_000) + "\"")
        let cut = try #require(try adapter.read(long).permissions.first)
        #expect(cut.details.isIncomplete)
        #expect(cut.details.options.map(\.id) == ["deny"])
        #expect(throws: ChatError.invalidAction) {
            try adapter.apply(.replyToPermission(turnID: turn.id, id: cut.id, optionID: "allow"))
        }
        #expect(try adapter.apply(.replyToPermission(turnID: turn.id, id: cut.id, optionID: "deny")).writes.count == 1)
        let lost = try adapter.disconnect()
        #expect(lost.events.contains(.permissionResolved(id: permission.id, outcome: .unconfirmed)))
        #expect(lost.states == [.unknown])
    }

    @Test func claudeModesUseExplicitLaunchOverridesAndRequireEffectiveEffort() throws {
        var edits = controlled(.claudeCode, version: "2.1.358")
        let selection = ChatSelection(effort: "low", permissionMode: .acceptEdits)
        _ = try edits.apply(.applySelection(selection))
        #expect(edits.claudeSelectionArguments?.prefix(2) == ["--permission-mode", "acceptEdits"])
        #expect(edits.claudeSelectionArguments?.contains("--allow-dangerously-skip-permissions") == false)
        let open = try edits.apply(.open(cwd: sampleFolder, sessionID: claudeSession, resume: false))
        let settings = try edits.read(claudeReply(to: open))
        let missingEffort = #"{"applied":{"permissionMode":"acceptEdits","model":"sample-model"}}"#
        #expect(try edits.read(claudeReply(to: settings, payload: missingEffort)).events == [.selectionRejected(selection)])
        #expect(throws: ChatError.invalidAction) { try edits.apply(.send(turn: sampleTurn(), text: "hello")) }

        var full = controlled(.claudeCode, version: "2.1.358")
        let fullAccess = ChatSelection(permissionMode: .fullAccess)
        #expect(throws: ChatError.invalidAction) { try full.apply(.applySelection(fullAccess)) }
        _ = try full.apply(.applySelection(fullAccess, fullAccessConfirmed: true))
        #expect(full.claudeSelectionArguments?.prefix(2) == ["--permission-mode", "bypassPermissions"])
        #expect(full.claudeSelectionArguments?.contains("--allow-dangerously-skip-permissions") == true)
    }

    @Test func onlyClaudeAbortedStreamingResultConfirmsStop() throws {
        let turn = sampleTurn()
        let terminal = #"{"type":"result","session_id":"\#(claudeSession)","uuid":"result-1","subtype":"error_during_execution","is_error":true,"terminal_reason":"aborted_streaming"}"#
        var adapter = try claudeReady(turn)
        let interrupt = try adapter.apply(.interrupt(turnID: turn.id))
        #expect((try interrupt.onlyWrite()["request"] as? [String: String])?["subtype"] == "interrupt")
        #expect(try adapter.read(claudeReply(to: interrupt)).events.isEmpty)
        #expect(try adapter.apply(.interrupt(turnID: turn.id)).writes.isEmpty)
        #expect(try adapter.read(terminal).states == [.interrupted])
        var raced = try claudeReady(turn)
        _ = try raced.apply(.interrupt(turnID: turn.id))
        #expect(try raced.read(terminal.replacingOccurrences(of: "aborted_streaming", with: "other_error")).states == [.failed])
    }

    private func acpOptions(model: String = "default-model", effort: String = "high", mode: String = "default") -> String {
        #"[{"id":"mode","category":"mode","type":"select","currentValue":"\#(mode)","options":[{"value":"default"},{"value":"accept-edits"},{"value":"auto"}]},{"id":"model","category":"model","type":"select","currentValue":"\#(model)","options":[{"value":"default-model"},{"value":"sample-model"}]},{"id":"thought_level","category":"thought_level","type":"select","currentValue":"\#(effort)","options":[{"value":"high"},{"value":"low"}]}]"#
    }

    private func acpReady() throws -> ChatAdapter {
        // This fixture is a future version with a hypothetical proof of safe Ask mode.
        var adapter = controlled(.antigravity, version: "future-fixture")
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        _ = try adapter.read(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}"#)
        _ = try adapter.read(#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1","configOptions":\#(acpOptions())}}"#)
        return adapter
    }

    @Test func acpConfirmsEachSelectionStepAndCancelsTheOriginalPrompt() throws {
        var adapter = try acpReady()
        #expect(adapter.capabilities.permissionModes == [.ask, .acceptEdits])
        let select = try adapter.apply(.applySelection(desired)).onlyWrite()
        #expect(select["method"] as? String == "session/set_config_option")
        #expect((select["params"] as? [String: String])?["configId"] == "model")
        let model = try adapter.read(#"{"jsonrpc":"2.0","id":3,"result":{"configOptions":\#(acpOptions(model: "sample-model"))}}"#)
        #expect((try model.onlyWrite()["params"] as? [String: String])?["configId"] == "thought_level")
        let effort = try adapter.read(#"{"jsonrpc":"2.0","id":4,"result":{"configOptions":\#(acpOptions(model: "sample-model", effort: "low"))}}"#)
        #expect(effort.events.contains(.selectionConfirmed(desired)))

        let turn = sampleTurn()
        _ = try adapter.apply(.send(turn: turn, text: "hello"))
        let request = #"{"jsonrpc":"2.0","id":41,"method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"cmd","kind":"execute","title":"Read","rawInput":{"command":"echo fixture","cwd":"/workspace/example"}},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}"#
        let first = try #require(try adapter.read(request).permissions.first)
        let missing = request.replacingOccurrences(of: "41", with: "42")
            .replacingOccurrences(of: #","rawInput":{"command":"echo fixture","cwd":"/workspace/example"}"#, with: "")
        let second = try #require(try adapter.read(missing).permissions.first)
        #expect(second.details.isIncomplete)
        let denied = try #require(try adapter.read(missing.replacingOccurrences(of: "42", with: "43")).permissions.first)
        let refusal = try adapter.apply(.replyToPermission(turnID: turn.id, id: denied.id, optionID: "no")).onlyWrite()
        #expect((refusal["result"] as? [String: [String: String]])?["outcome"] == ["outcome": "selected", "optionId": "no"])
        #expect(try adapter.apply(.replyToPermission(turnID: turn.id, id: first.id, optionID: "once")).writes.count == 1)
        let stop = try adapter.apply(.interrupt(turnID: turn.id))
        let frames = try stop.writes.map { try #require(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        #expect(frames.count == 2)
        #expect(frames.first?["method"] as? String == "session/cancel")
        #expect(frames.first?["id"] == nil)
        #expect(frames.last?["id"] as? Int == 42)
        #expect(stop.states.isEmpty)
        #expect(try adapter.read(#"{"jsonrpc":"2.0","id":9,"result":{"stopReason":"cancelled"}}"#).events.isEmpty)
        let result = try adapter.read(#"{"jsonrpc":"2.0","id":5,"result":{"stopReason":"cancelled"}}"#)
        #expect(result.states == [.accepted, .interrupted])
        #expect(result.events.contains(.permissionResolved(id: first.id, outcome: .unconfirmed)))
        #expect(result.events.contains(.permissionResolved(id: second.id, outcome: .cancelled)))
    }

    @Test func acpRejectsMismatchedConfigurationInsteadOfRetrying() throws {
        var adapter = try acpReady()
        _ = try adapter.apply(.applySelection(desired))
        let mismatch = try adapter.read(#"{"jsonrpc":"2.0","id":3,"result":{"configOptions":\#(acpOptions())}}"#)
        #expect(mismatch.writes.isEmpty)
        #expect(mismatch.events.contains(.selectionRejected(desired)))
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.send(turn: sampleTurn(), text: "hello")) }
    }

    @Test(arguments: [
        ["contextWindowExceeded", "contextFull"], ["usageLimitExceeded", "quota"], ["rateLimitExceeded", "limit"],
    ])
    func codexErrorKindsRemainDistinct(_ values: [String]) throws {
        var adapter = try codexReady()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "hello"))
        let reply = #"{"id":3,"error":{"code":-32603,"data":{"codexErrorInfo":"\#(values[0])"}}}"#
        #expect(try adapter.read(reply).turns.first?.failureReason?.rawValue == values[1])
    }
}
