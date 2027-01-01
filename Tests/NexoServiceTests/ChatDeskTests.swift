import Foundation
@testable import NexoChat
@testable import NexoChatStorage
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization
import Testing

let fakeEmail = "person" + "@" + "example.com"

/// Stands for the CLI of a chat and its process. It opens by itself, and the test says the rest.
final class FakeChatCLI: ChatTransport {
    let launch: ChatLaunch
    let provider: ChatProvider
    private let onEvent: @Sendable (ChatProcessEvent) -> Void
    /// One thing at a time, as the queue of a real process.
    private let queue = DispatchQueue(label: "nexo.fake-chat")
    private let state: Mutex<State>

    struct State {
        var lines: [String] = []
        var behavior: FakeChatRuntime.Behavior
        var hasEnded = false
        var prompts: [(number: Int, id: String, text: String)] = []
        var turns = 0
        var compactions = 0
        /// What it did not say yet.
        var opened: String?
    }

    init(_ launch: ChatLaunch, _ provider: ChatProvider, _ behavior: FakeChatRuntime.Behavior, _ onEvent: @escaping @Sendable (ChatProcessEvent) -> Void) {
        self.launch = launch
        self.provider = provider
        self.onEvent = onEvent
        state = Mutex(State(behavior: behavior))
    }

    /// Everything that came in.
    var lines: [String] { state.withLock { $0.lines } }
    var prompts: [String] { state.withLock { $0.prompts.map(\.text) } }
    var compactions: Int { state.withLock { $0.compactions } }
    var hasEnded: Bool { state.withLock { $0.hasEnded } }

    func send(_ json: Data, id: UInt64) -> ChatSubmission {
        guard !hasEnded else { return .closed }
        let line = String(decoding: json, as: UTF8.self)
        queue.async { [self] in take(line, id) }
        return .queued
    }

    func stop() {
        guard !state.withLock({ $0.behavior.staysAfterStop }) else { return }
        end()
    }

    /// What it says last, and its end.
    func end(saying lines: [String] = [], code: Int32 = 0) {
        queue.async { [self] in
            guard state.withLock({ state in
                defer { state.hasEnded = true }
                return !state.hasEnded
            }) else { return }
            // The exit is known before the last lines are read.
            onEvent(.exited(code))
            lines.forEach { onEvent(.line(Data($0.utf8))) }
            onEvent(.outputClosed)
            onEvent(.finished(observedProcessesGone: !state.withLock { $0.behavior.leavesDoubt }))
        }
    }

    func say(_ lines: String...) {
        queue.async { [self] in
            guard !hasEnded else { return }
            lines.forEach { onEvent(.line(Data($0.utf8))) }
        }
    }

    private func take(_ line: String, _ id: UInt64) {
        guard !hasEnded, let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        let behavior = state.withLock { state in
            state.lines.append(line)
            return state.behavior
        }
        let isPrompt = ["turn/start", "thread/compact/start"].contains(object["method"] as? String) || object["type"] as? String == "user"
        if isPrompt, behavior.failsPrompt {
            onEvent(.inputFailed(id: id, acceptedBytes: 0, error: EPIPE))
            return onEvent(.outputClosed)
        }
        onEvent(.inputWritten(id: id))
        func say(_ line: String) { onEvent(.line(Data(line.utf8))) }
        switch (provider, object["method"] as? String ?? object["type"] as? String) {
        case (.codex, "initialize"): say(#"{"id":\#(object["id"]!),"result":{"userAgent":"codex/0.180.0"}}"#)
        case (.codex, "config/read"):
            guard let servers = behavior.configuredServers else { return say(#"{"id":\#(object["id"]!),"error":{"code":-32603,"message":"x"}}"#) }
            say(#"{"id":\#(object["id"]!),"result":{"config":{"model":"x","mcp_servers":\#(servers)},"origins":{}}}"#)
        case (.codex, "account/read"): say(#"{"id":\#(object["id"]!),"result":\#(behavior.account)}"#)
        case (.codex, "account/rateLimits/read"), (.codex, "skills/list"):
            let answer = object["method"] as? String == "skills/list" ? behavior.skills : behavior.limits
            guard let answer else { return }
            say(#"{"id":\#(object["id"]!),"result":\#(answer.replacing("$CWD", with: launch.directory))}"#)
        case (.codex, "thread/start"), (.codex, "thread/resume"):
            let sandbox = behavior.opensWider ? "dangerFullAccess" : "readOnly"
            let opened = #"{"id":\#(object["id"]!),"result":{"thread":{"id":"thread-1"},"approvalPolicy":"untrusted","approvalsReviewer":"user","cwd":"\#(launch.directory)","model":"sample-model","reasoningEffort":"low","sandbox":{"type":"\#(sandbox)"}}}"#
            if behavior.staysSilent { state.withLock { $0.opened = opened } } else { say(opened) }
        case (.codex, "turn/start"):
            let params = object["params"] as? [String: Any], input = params?["input"] as? [[String: Any]]
            keepPrompt(object["id"] as? Int ?? 0, params?["clientUserMessageId"] as? String, input?.first?["text"] as? String)
        case (.codex, "thread/compact/start"):
            state.withLock { $0.compactions += 1 }
            say(#"{"id":\#(object["id"]!),"result":{}}"#)
        case (.codex, "thread/turns/list"):
            let asked = behavior.history.map { #"{"id":"t-1","status":"\#($0.status)","items":[{"type":"userMessage","id":"u","clientId":"\#($0.message)"}]}"# }
            say(#"{"id":\#(object["id"]!),"result":{"data":[\#(asked ?? "")]}}"#)
        case (.antigravity, "initialize"): say(#"{"jsonrpc":"2.0","id":\#(object["id"]!),"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}"#)
        case (.antigravity, "session/new"), (.antigravity, "session/load"):
            say(#"{"jsonrpc":"2.0","id":\#(object["id"]!),"result":{"sessionId":"agy-1","configOptions":\#(Self.modes("default"))}}"#)
        case (.antigravity, "session/prompt"): keepPrompt(object["id"] as? Int ?? 0, nil, line)
        case (.claudeCode, "control_request"):
            let request = object["request"] as? [String: Any], id = object["request_id"] as? String ?? ""
            let payload = switch request?["subtype"] as? String {
            case "get_settings": #"{"applied":{"permissionMode":"default","model":"sample-model","effort":null}}"#
            case "get_context_usage": behavior.usage ?? "{}"
            case "initialize": behavior.commands ?? "{}"
            default: "{}"
            }
            say(#"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":\#(payload)}}"#)
        case (.claudeCode, "user"):
            let content = (object["message"] as? [String: Any])?["content"] as? [[String: Any]]
            keepPrompt(0, object["uuid"] as? String, content?.first?["text"] as? String)
            say(#"{"type":"system","subtype":"init","session_id":"\#(session)"}"#)
            say(#"{"type":"user","session_id":"\#(session)","isReplay":true,"uuid":"\#(object["uuid"]!)","message":{"role":"user","content":""}}"#)
        default: break
        }
    }

    private func keepPrompt(_ number: Int, _ id: String?, _ text: String?) {
        state.withLock { $0.prompts.append((number, id ?? "", text ?? "")) }
    }

    /// Of Claude Code, which takes it in the command line.
    var session: String {
        launch.arguments.firstIndex { $0 == "--session-id" || $0 == "--resume" }.map { launch.arguments[$0 + 1] } ?? ""
    }

    // MARK: Antigravity

    private static func modes(_ current: String) -> String {
        #"[{"id":"mode","category":"mode","type":"select","currentValue":"\#(current)","options":[{"value":"default"},{"value":"accept-edits"}]}]"#
    }

    /// Somebody, or the CLI itself, changed what it may do.
    func changeMode(to mode: String) {
        say(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-1","update":{"sessionUpdate":"config_option_update","configOptions":\#(Self.modes(mode))}}}"#)
    }

    func completePrompt() {
        say(#"{"jsonrpc":"2.0","id":\#(state.withLock { $0.prompts.last?.number ?? 0 }),"result":{"stopReason":"end_turn"}}"#)
    }

    // MARK: Codex

    /// After it stayed silent.
    func open() { if let opened = state.withLock({ $0.opened }) { say(opened) } }

    private var turn: String { "t-\(state.withLock { $0.turns })" }

    /// It took the last message and works on it.
    func accept() {
        let number = state.withLock { state in
            state.turns += 1
            return state.prompts.last?.number ?? 0
        }
        say(#"{"id":\#(number),"result":{"turn":{"id":"\#(turn)","status":"inProgress","items":[]}}}"#)
    }

    private func item(_ method: String, _ rest: String) -> String {
        #"{"method":"item/\#(method)","params":{"threadId":"thread-1","turnId":"\#(turn)",\#(rest)}}"#
    }

    func startText(_ id: String = "m-1") { say(item("started", #""item":{"id":"\#(id)","type":"agentMessage","text":""}"#)) }
    func stream(_ text: String, _ id: String = "m-1") { say(item("agentMessage/delta", #""itemId":"\#(id)","delta":"\#(text)""#)) }
    func endText(_ text: String, _ id: String = "m-1") {
        say(item("completed", #""item":{"id":"\#(id)","type":"agentMessage","text":"\#(text)"}"#))
    }

    func complete(_ status: String = "completed") {
        say(completion(status))
    }

    func completion(_ status: String = "completed") -> String {
        #"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"\#(turn)","items":[],"status":"\#(status)"}}}"#
    }

    /// How much of the window the last call left in use. The sum says another thing.
    func measure(_ used: Int) {
        say(#"{"method":"thread/tokenUsage/updated","params":{"threadId":"thread-1","turnId":"\#(turn)","tokenUsage":{"total":{"totalTokens":9000000},"last":{"totalTokens":\#(used)},"modelContextWindow":200000}}}"#)
    }

    /// It ends what it was asked to compact. Without `isDone` it says nothing of having done it.
    func endCompaction(isDone: Bool = true) {
        let turn = "k-\(compactions)", item = #""item":{"type":"contextCompaction","id":"\#(turn)"}"#
        say(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"\#(turn)","status":"inProgress","items":[]}}}"#)
        if isDone {
            for method in ["started", "completed"] {
                say(#"{"method":"item/\#(method)","params":{"threadId":"thread-1","turnId":"\#(turn)",\#(item)}}"#)
            }
        }
        say(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"\#(turn)","items":[],"status":"completed"}}}"#)
    }

    func fail(_ error: String) {
        say(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"\#(turn)","items":[],"status":"failed","error":{"codexErrorInfo":"\#(error)"}}}}"#)
    }

    /// It says that it does not take the last message, after it started to answer.
    func refuseLate(_ error: String) {
        startText()
        say(#"{"id":\#(state.withLock { $0.prompts.last?.number ?? 0 }),"error":{"code":-32603,"data":{"codexErrorInfo":"\#(error)"}}}"#)
    }

    func ask(_ number: Int = 70) {
        say(#"{"id":\#(number),"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"\#(turn)","itemId":"cmd-1","approvalId":"ask-\#(number)","command":"echo fixture","cwd":"/workspace/example","commandActions":[{"type":"unknown","command":"echo fixture"}],"availableDecisions":["accept","cancel"]}}"#)
    }

    /// It gives some work to a subagent.
    func startChild() {
        say(item("started", #""item":{"id":"c-1","type":"collabAgentToolCall","tool":"spawnAgent","status":"inProgress","prompt":"Look","senderThreadId":"thread-1","receiverThreadIds":["child-1"],"agentsStates":{"child-1":{"status":"running"}}}"#))
    }

    /// Also after the answer that started it is over.
    func childWorks() {
        say(#"{"method":"thread/status/changed","params":{"threadId":"child-1","status":{"type":"active","activeFlags":[]}}}"#)
    }

    func childEnds() {
        say(#"{"method":"turn/completed","params":{"threadId":"child-1","turn":{"id":"ct-1","items":[],"status":"completed"}}}"#)
    }

    func confirmAnswer(_ number: Int = 70) {
        say(#"{"method":"serverRequest/resolved","params":{"threadId":"thread-1","requestId":\#(number)}}"#)
    }
}

final class FakeChatRuntime: ChatRuntime {
    struct Behavior {
        var failsPrompt = false
        /// Never says that it opened.
        var staysSilent = false
        /// Is told to stop and goes on, until the test ends it.
        var staysAfterStop = false
        /// Says this much before whoever starts it has it in hands.
        var flood = 0
        /// Opens with more than what was asked for.
        var opensWider = false
        /// The system does not say that everything it started is gone.
        var leavesDoubt = false
        /// What Claude Code answers about its window.
        var usage: String?
        /// What it answers about the last turn.
        var history: (message: String, status: String)?
        /// The servers in the configuration of Codex. `nil` when it does not tell.
        var configuredServers: String? = "{}"
        var account = #"{"account":{"type":"chatgpt","email":"\#(fakeEmail)","planType":"plus"},"requiresOpenaiAuth":true}"#
        /// Without these, the question stays without an answer.
        var limits: String?
        var skills: String?
        /// Of Claude Code.
        var commands: String?
        /// What the person has in the environment.
        var variables: [String: String] = [:]
    }

    let capacity: Int
    private let isProven: Bool
    /// Of what it tells of its window, and of the ways to compact.
    private let provesContext: Bool
    /// Of the usage, the skills, the servers and the images.
    private let provesOptions: Bool
    private let isolatesServers: Bool
    private let state = Mutex((behavior: Behavior(), clis: [FakeChatCLI]()))
    /// Before a process starts.
    private let onStart: Mutex<(@Sendable () -> Void)?> = Mutex(nil)
    /// When somebody looks for the CLI.
    private let onLook: Mutex<(@Sendable () -> Void)?> = Mutex(nil)
    /// After it read a variable of the person.
    private let onVariable: Mutex<(@Sendable () -> Void)?> = Mutex(nil)

    init(
        capacity: Int = 4, isProven: Bool = true, provesContext: Bool = false, provesOptions: Bool = false, isolatesServers: Bool = true
    ) {
        self.capacity = capacity
        self.isProven = isProven
        self.provesContext = provesContext
        self.provesOptions = provesOptions
        self.isolatesServers = isolatesServers
    }

    func variable(_ name: String) -> String? {
        let value = state.withLock { $0.behavior.variables[name] }
        onVariable.withLock { $0 }?()
        return value
    }

    var clis: [FakeChatCLI] { state.withLock { $0.clis } }
    func behave(_ change: (inout Behavior) -> Void) { state.withLock { change(&$0.behavior) } }
    func beforeStart(_ action: @escaping @Sendable () -> Void) { onStart.withLock { $0 = action } }
    func whenVariableIsRead(_ action: @escaping @Sendable () -> Void) { onVariable.withLock { $0 = action } }
    func whenLooking(_ action: @escaping @Sendable () -> Void) { onLook.withLock { $0 = action } }

    func installation(of provider: ChatProvider) async -> ChatInstallation? {
        onLook.withLock { $0 }?()
        return ChatInstallation(provider: provider, executable: "/fixture/\(provider.rawValue)", version: "1.0.0")
    }

    func evidence(for installation: ChatInstallation, account: UUID) -> ChatControlEvidence? {
        guard isProven else { return nil }
        return ChatControlEvidence(
            provider: installation.provider, version: installation.version, accountID: account.uuidString.lowercased(), interrupt: true,
            permissionReplies: true, allowOnce: [.command], permissionModes: [.ask], contextUsage: provesContext,
            compactionMarks: provesContext, compaction: provesContext, autoCompactControl: provesContext,
            usage: provesOptions, skills: provesOptions, serverTransports: provesOptions ? [.stdio, .http] : [], isolatesServers: isolatesServers,
            images: provesOptions, artifacts: provesOptions
        )
    }

    func start(
        _ launch: ChatLaunch, onEvent: @escaping @Sendable (ChatProcessEvent) -> Void
    ) throws(ChatTransportFailure) -> any ChatTransport {
        onStart.withLock { $0 }?()
        return state.withLock { state in
            let provider = ChatProvider(rawValue: String(launch.executable.dropFirst("/fixture/".count)))!
            let cli = FakeChatCLI(launch, provider, state.behavior, onEvent)
            state.clis.append(cli)
            if state.behavior.flood > 0 { onEvent(.line(Data(repeating: 0x20, count: state.behavior.flood))) }
            return cli
        }
    }
}

/// What a window hears, without a socket.
final class FakeChatWindow: Sendable {
    private let state = Mutex((frames: [Frame](), queued: 0, number: 0))
    let window: ChatWindow

    init() {
        let box = Mutex<FakeChatWindow?>(nil)
        window = ChatWindow(send: { frame in box.withLock { $0 }?.receive(frame) }, queuedBytes: { box.withLock { $0 }?.queued ?? 0 })
        box.withLock { $0 = self }
    }

    private func receive(_ frame: Frame) { state.withLock { $0.frames.append(frame) } }
    var queued: Int {
        get { state.withLock { $0.queued } }
        set { state.withLock { $0.queued = newValue } }
    }

    func nextNumber() -> Int {
        state.withLock { state in
            state.number += 1
            return state.number
        }
    }

    var isEmpty: Bool { state.withLock { $0.frames.isEmpty } }
    func hasText(_ text: String) -> Bool { state.withLock { $0.frames }.contains { $0.body.range(of: Data(text.utf8)) != nil } }

    func reply(_ n: Int) -> ChatReply? {
        state.withLock { $0.frames }.lazy.filter { (try? Message.readNumber($0.body)) == n }
            .compactMap { try? Message.readResponse($0.body, as: ChatReply.self) }.first
    }

    var updates: [ChatDTO.Update] {
        state.withLock { $0.frames }.compactMap { frame in
            guard let event = try? Message.readEvent(frame.body), case .chatUpdate(let update) = event else { return nil }
            return update
        }
    }

    /// The updates that came after an answer, by the order they went out.
    func revisions(after n: Int) -> [UInt64] {
        let frames = state.withLock { $0.frames }
        let start = frames.firstIndex { (try? Message.readNumber($0.body)) == n } ?? 0
        return frames[start...].compactMap { frame in
            guard let event = try? Message.readEvent(frame.body), case .chatUpdate(let update) = event else { return nil }
            return update.revision
        }
    }
}

/// One that exists, by its real path: the temporary folder of a Mac is behind a link.
private func newFolder(_ name: String) throws -> URL {
    let folder = TestFolder.new(name)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return URL(filePath: try #require(GitCommand.resolved(folder.path)), directoryHint: .isDirectory)
}

/// A service folder with a project, the desk of its chats and a window.
final class ChatScene: Sendable {
    let base: URL
    let project = UUID()
    let runtime: FakeChatRuntime
    let desk: ChatDesk
    let screen = FakeChatWindow()

    var service: URL { base.appending(path: "service", directoryHint: .isDirectory) }
    var folder: URL { base.appending(path: "project", directoryHint: .isDirectory) }
    var store: ChatStore { ChatProfiles.forService(service).chats }
    var servers: ChatServersSnapshot { ChatProfiles.forService(service).servers.snapshot() }

    static var timing: ChatTiming {
        var timing = ChatTiming()
        timing.opening = .seconds(5)
        timing.save = .milliseconds(5)
        timing.retry = .milliseconds(30)
        timing.interruption = .milliseconds(200)
        timing.lastInterruption = .milliseconds(200)
        timing.probe = .seconds(2)
        timing.ending = .seconds(2)
        timing.lastEnding = .seconds(2)
        return timing
    }

    /// For a CLI that says that it stopped, however late this test gets its turn.
    static var patientTiming: ChatTiming {
        var timing = timing
        timing.interruption = .seconds(30)
        timing.lastInterruption = .seconds(30)
        return timing
    }

    init(
        runtime: FakeChatRuntime = FakeChatRuntime(), timing: ChatTiming = ChatScene.timing, worktrees: WorktreeReport = .noRepository,
        isStill: Bool = true, now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        self.runtime = runtime
        base = try newFolder("chat-desk")
        try FileManager.default.createDirectory(at: base.appending(path: "service"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appending(path: "project"), withIntermediateDirectories: true)
        desk = Self.desk(base.appending(path: "service", directoryHint: .isDirectory), runtime, timing, worktrees, isStill, now)
        try register(folder.path)
    }

    private static func desk(
        _ service: URL, _ runtime: FakeChatRuntime, _ timing: ChatTiming, _ worktrees: WorktreeReport, _ isStill: Bool,
        _ now: @escaping @Sendable () -> Date = { Date() }
    ) -> ChatDesk {
        ChatDesk(
            profiles: .forService(service, now: now), places: ChatPlaces(
                service: service, home: "/fixture/home", readWorktrees: { _ in worktrees }, checkWorktree: { _, _ in isStill }
            ), runtime: runtime, timing: timing, now: now
        )
    }

    /// The next service, after this one is gone without saying so.
    func nextDesk(_ runtime: FakeChatRuntime = FakeChatRuntime()) -> ChatDesk {
        Self.desk(service, runtime, Self.timing, .noRepository, true)
    }

    /// Of a chat that is read without a desk.
    func environment() -> ChatEnvironment {
        ChatEnvironment(
            epoch: UUID(), profiles: .forService(service), places: ChatPlaces(
                service: service, home: "/fixture/home", readWorktrees: { _ in .noRepository }, checkWorktree: { _, _ in true }
            ), runtime: FakeChatRuntime(), timing: Self.timing, now: { Date() }, gauge: ChatGauge(), makeRoom: { _ in false }
        )
    }

    func register(_ path: String) throws {
        let list = #"{"version":1,"workspaces":[{"id":"\#(project)","folder":"\#(path)","usesGit":false}]}"#
        try Data(list.utf8).write(to: base.appending(path: "workspaces.json"))
    }

    func file(_ path: String, _ text: String = "sample") throws {
        let url = folder.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @discardableResult
    func ask(_ request: ChatRequest, _ other: ChatDesk? = nil, on screen: FakeChatWindow? = nil) async throws -> ChatReply {
        let screen = screen ?? self.screen, n = screen.nextNumber()
        await (other ?? desk).respond(request, n, screen.window)
        return try #require(screen.reply(n))
    }

    func snapshot(_ chat: ChatDTO.Reference, _ other: ChatDesk? = nil, on screen: FakeChatWindow? = nil) async throws -> ChatDTO.Snapshot {
        let reply = try await ask(.attach(chat), other, on: screen)
        guard case .snapshot(let snapshot) = reply else { throw Unexpected(reply: reply) }
        return snapshot
    }

    struct Unexpected: Error { let reply: ChatReply }

    func account(_ provider: ChatProvider = .codex) async throws -> UUID {
        guard case .accounts(let accounts) = try await ask(.accounts(nil)) else { throw CancellationError() }
        let reply = try await ask(.accounts(.init(expecting: accounts.revision, kind: .add(provider: provider.dto, name: "Studio \(UUID().uuidString.prefix(4))"))))
        guard case .accounts(let changed) = reply, let id = changed.changed else { throw Unexpected(reply: reply) }
        return id
    }

    /// A chat with its account chosen, and nothing said.
    func chat(_ provider: ChatProvider = .codex, place: ChatDTO.Place? = nil, account: UUID? = nil) async throws -> ChatDTO.Reference {
        let reply = try await ask(.open(id: UUID(), place: place ?? .project(project, worktree: nil), provider: provider.dto))
        guard case .chat(let summary) = reply else { throw Unexpected(reply: reply) }
        let account = if let account { account } else { try await self.account(provider) }
        let chosen = try await snapshot(summary.chat).selection
        let selected = try await ask(.select(
            summary.chat, .init(accountID: account), operation: UUID(), expecting: chosen.revision, isFullAccessConfirmed: false
        ))
        guard case .selection = selected else { throw Unexpected(reply: selected) }
        return summary.chat
    }

    /// Until the message is in the CLI.
    @discardableResult
    func send(_ text: String, to chat: ChatDTO.Reference, id: UUID = UUID()) async throws -> (ChatDTO.Receipt, FakeChatCLI) {
        let sent = runtime.clis.reduce(0) { $0 + $1.prompts.count }
        let reply = try await ask(.send(chat, ChatDTO.Draft(id: id, text: text)))
        guard case .sent(let receipt) = reply else { throw Unexpected(reply: reply) }
        try #require(await until { self.runtime.clis.reduce(0) { $0 + $1.prompts.count } == sent + 1 })
        return (receipt, try #require(runtime.clis.last))
    }

    func saved(_ chat: ChatDTO.Reference) throws -> ChatConversation {
        let result = store.read(chat.id, in: ChatKey(chat).workspace)
        guard case .loaded(let conversation, _) = result else { throw CancellationError() }
        return conversation
    }

    func state(_ chat: ChatDTO.Reference) async throws -> ChatDTO.Turn.State? { try await snapshot(chat, on: FakeChatWindow()).turn?.state }

    func until(_ condition: () async throws -> Bool) async rethrows -> Bool { try await waitUntil(.seconds(10), condition) }

    /// Of a file or folder of the chat.
    func url(_ chat: ChatDTO.Reference, _ name: String) -> URL {
        service.appending(path: "chats/\(ChatKey(chat).workspace.uuidString.lowercased())/\(chat.id.uuidString.lowercased())/\(name)")
    }
}

@Suite struct ChatDeskTests {
    // MARK: A whole turn

    @Test func `a message is on the disk before the answer, and its turn goes to the end`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let before = try await scene.snapshot(chat)
        #expect(before.continuity == .new && before.turn == nil && before.capabilities.permissions == [.ask])
        let (receipt, cli) = try await scene.send("Find the blue circle\nplease", to: chat)
        let saved = try scene.saved(chat)
        #expect(saved.turns.map(\.id) == [receipt.turnID] && saved.hasMessage(receipt.messageID))
        #expect(saved.record.title == "Find the blue circle")
        #expect(cli.prompts == ["Find the blue circle\nplease"])
        #expect(cli.launch.directory == scene.folder.path && cli.launch.directoryIdentity != nil)

        cli.accept()
        cli.startText()
        cli.stream("Blue")
        #expect(await scene.until { scene.screen.updates.contains { if case .text(let live) = $0.change { live.text == "Blue" } else { false } } })
        let during = try await scene.snapshot(chat, on: FakeChatWindow())
        #expect(during.live.map(\.text) == ["Blue"] && during.turn?.state == .running && during.connection == .ready)
        cli.endText("Blue circle.")
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        let after = try await scene.snapshot(chat)
        #expect(after.live.isEmpty && after.continuity == .resumable && !after.summary.isActive && after.selection.status == .confirmed)
        #expect(after.selection.confirmedModel == "sample-model")
        let texts = after.page.entries.compactMap { if case .message(let message) = $0.item { message.text } else { nil } }
        #expect(texts == ["Find the blue circle\nplease", "Blue circle."])
        #expect(try scene.saved(chat).entries().count == 2)

        // The same process takes the next one.
        let (_, again) = try await scene.send("And the red one?", to: chat)
        #expect(again === cli && scene.runtime.clis.count == 1)
    }

    @Test func `nothing is missing between the state and the updates after it`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.startText()
        let writing = Task { for number in 0..<200 { cli.stream("\(number),") } }
        let screen = FakeChatWindow()
        let snapshot = try await scene.snapshot(chat, on: screen)
        await writing.value
        let all = (0..<200).map { "\($0)," }.joined()
        func text() -> String {
            screen.updates.reduce(snapshot.live.first?.text ?? "") { if case .text(let live) = $1.change { $0 + live.text } else { $0 } }
        }
        #expect(await scene.until { text() == all })
        let revisions = screen.revisions(after: 1)
        #expect(revisions == (0..<UInt64(revisions.count)).map { snapshot.revision + 1 + $0 })
    }

    @Test func `Claude Code gets a process for each turn, and the next one resumes the session`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(.claudeCode)
        let (_, first) = try await scene.send("Hello", to: chat)
        #expect(first.launch.arguments.contains("--session-id") && first.launch.arguments.contains("--permission-mode"))
        #expect(first.launch.environment["CLAUDE_CONFIG_DIR"] != nil)
        #expect(try await scene.until { try await scene.state(chat) == .accepted })
        first.say(#"{"type":"result","session_id":"\#(first.session)","uuid":"r-1","subtype":"success","is_error":false,"result":""}"#)
        #expect(await scene.until { first.hasEnded })
        #expect(try await scene.state(chat) == .completed)
        let (_, second) = try await scene.send("Again", to: chat)
        #expect(second !== first && second.launch.arguments.contains("--resume") && second.session == first.session)
        #expect(second.prompts == ["Again"])
    }

    @Test func `a provider without proof never starts, and nothing is saved`() async throws {
        let scene = try ChatScene(runtime: FakeChatRuntime(isProven: false)), chat = try await scene.chat()
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) == .refused(.providerUnavailable))
        #expect(scene.runtime.clis.isEmpty)
        #expect(try scene.saved(chat).turns.isEmpty)
        #expect(ChatProof.released.isEmpty)
    }

    @Test func `a CLI that opens with more than what was asked gets nothing`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        scene.runtime.behave { $0.opensWider = true }
        guard case .sent = try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(try await scene.until { try await scene.state(chat) == .failed })
        let cli = try #require(scene.runtime.clis.first)
        #expect(cli.prompts.isEmpty && cli.hasEnded)
        #expect(try await scene.snapshot(chat).selection.status != .confirmed)
    }

    @Test func `no more processes than there is room for, and a turn never ends for another chat`() async throws {
        let scene = try ChatScene(runtime: FakeChatRuntime(capacity: 1)), account = try await scene.account()
        let first = try await scene.chat(account: account), second = try await scene.chat(account: account)
        let (_, cli) = try await scene.send("Hello", to: first)
        #expect(try await scene.ask(.send(second, ChatDTO.Draft(text: "Hi"))) == .refused(.limitExceeded))
        #expect(!cli.hasEnded)
        cli.accept()
        cli.complete()
        #expect(try await scene.until { try await scene.state(first) == .completed })
        let (_, other) = try await scene.send("Hi", to: second)
        #expect(cli.hasEnded && !other.hasEnded)
    }

    // MARK: The same message again

    @Test func `a repeated message is answered again and sent once, also by the next service`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), id = UUID()
        let (receipt, cli) = try await scene.send("Hello", to: chat, id: id)
        let repeated = ChatReply.sent(.init(messageID: id, turnID: receipt.turnID, isRepeated: true))
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(id: id, text: "Hello"))) == repeated)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(id: id, text: "Hello!"))) == .refused(.conflict))
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Other"))) == .refused(.turnActive))
        #expect(cli.prompts.count == 1)

        // The answer was lost, and so was the service.
        let runtime = FakeChatRuntime(), next = scene.nextDesk(runtime)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(id: id, text: "Hello")), next) == repeated)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(id: id, text: "é")), next) == .refused(.conflict))
        #expect(try await scene.snapshot(chat, next).turn?.state == .unknown)
        #expect(runtime.clis.isEmpty)
    }

    @Test func `two ways to write the same accent are two messages`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), id = UUID()
        try await scene.send("caf\u{E9}", to: chat, id: id)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(id: id, text: "cafe\u{301}"))) == .refused(.conflict))
    }

    // MARK: The end of a service

    @Test func `a message that never went out is told from one that may have`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        scene.runtime.behave { $0.staysSilent = true }
        guard case .sent(let receipt) = try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(await scene.until { scene.runtime.clis.first?.lines.isEmpty == false })
        // The service is gone between the message and the attempt.
        let first = scene.nextDesk()
        let unsent = try await scene.snapshot(chat, first)
        #expect(unsent.turn?.id == receipt.turnID && unsent.turn?.state == .failed && unsent.turn?.failure == .processExited)

        let other = try ChatScene(), sent = try await other.chat()
        try await other.send("Hello", to: sent)
        #expect(other.store.readSession(ChatSessionFile.self, of: sent.id, in: other.project).value?.attempt != nil)
        let runtime = FakeChatRuntime(), second = other.nextDesk(runtime)
        #expect(try await other.snapshot(sent, second).turn?.state == .unknown)
        #expect(try other.saved(sent).turns.last?.turn.state == .unknown)
        #expect(runtime.clis.isEmpty)
    }

    @Test func `the copy of before is whole and has no turn going on, and nothing is allowed by it`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        try await scene.send("Hello", to: chat)
        // A second write leaves the first one in the copy.
        _ = try await scene.ask(.rename(chat, title: "Mine"))
        let head = scene.url(chat, "chat.json"), copy = try Data(contentsOf: scene.url(chat, "chat.json.previous"))
        try Data("{".utf8).write(to: head)
        let next = scene.nextDesk(), snapshot = try await scene.snapshot(chat, next)
        #expect(snapshot.turn?.state == .unknown && !snapshot.summary.isActive)
        #expect(snapshot.recovery?.usedPrevious == true)
        #expect(snapshot.selection.desired == nil)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Again")), next) == .refused(.accountRequired))
        #expect(!copy.isEmpty)
        // The damaged file stays for somebody to look at.
        let names = try FileManager.default.contentsOfDirectory(atPath: head.deletingLastPathComponent().path)
        #expect(names.contains("chat.json.corrupted"))
        #expect(try scene.saved(chat).activeTurn == nil)
    }

    @Test func `the end of the service stops the CLI and leaves the turn in doubt`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        #expect(scene.desk.isBusy)
        await scene.desk.end()
        #expect(cli.hasEnded && !scene.desk.isBusy)
        #expect(try scene.saved(chat).turns.last?.turn.state == .unknown)
        #expect(try await scene.ask(.list(project: nil, after: nil)) == .refused(.serviceUnavailable))
    }

    // MARK: The end of a CLI

    @Test func `what a CLI said before it ended still counts`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.startText()
        cli.endText("Done.")
        #expect(try await scene.until { try await scene.state(chat) == .running })
        cli.end(saying: [cli.completion()], code: -9)
        #expect(try await scene.until { try await scene.snapshot(chat).connection == .closed })
        #expect(try await scene.state(chat) == .completed)
    }

    @Test func `a CLI that dies in the middle leaves a doubt, and nothing is sent again`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (receipt, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.end(code: -9)
        #expect(try await scene.until { try await scene.state(chat) == .unknown })
        #expect(scene.runtime.clis.count == 1)
        #expect(try await scene.snapshot(chat).turn?.id == receipt.turnID)
    }

    @Test func `a prompt of which no byte was taken did not happen`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        scene.runtime.behave { $0.failsPrompt = true }
        guard case .sent = try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(try await scene.until { try await scene.state(chat) == .failed })
        // So the next one goes on with the same session.
        scene.runtime.behave { $0.failsPrompt = false }
        let (_, cli) = try await scene.send("Hello again", to: chat)
        #expect(cli.prompts == ["Hello again"])
    }

    @Test(arguments: [("completed", ChatDTO.Turn.State.completed), ("interrupted", .interrupted), ("inProgress", .unknown)])
    func `resuming asks how the turn in doubt ended, and sends nothing`(_ status: String, _ state: ChatDTO.Turn.State) async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (receipt, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.end()
        #expect(try await scene.until { try await scene.state(chat) == .unknown })
        scene.runtime.behave { $0.history = (receipt.messageID.uuidString.lowercased(), status) }
        #expect(try await scene.ask(.resume(chat)) == .done)
        #expect(await scene.until { scene.runtime.clis.count == 2 && scene.runtime.clis[1].lines.contains { $0.contains("turns\\/list") || $0.contains("turns/list") } })
        #expect(try await scene.until { try await scene.state(chat) == state })
        let resumed = scene.runtime.clis[1]
        #expect(resumed.lines.contains { $0.contains("resume") && $0.contains("thread-1") })
        #expect(resumed.prompts.isEmpty)
        #expect(try await scene.until { try await scene.ask(.resume(chat)) == .done })
    }

    @Test func `without a session that the CLI said, there is nothing to resume`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        #expect(try await scene.ask(.resume(chat)) == .refused(.nothingToResume))
    }

    @Test func `a chat does not go to another account by itself`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        let other = try await scene.account(), revision = try await scene.snapshot(chat).selection.revision
        #expect(try await scene.ask(.select(
            chat, .init(accountID: other), operation: UUID(), expecting: revision, isFullAccessConfirmed: false
        )) == .refused(.unsupported))
        guard case .accounts(let accounts) = try await scene.ask(.accounts(nil)) else { return #expect(Bool(false)) }
        let used = try #require(try await scene.snapshot(chat).selection.desired?.accountID)
        _ = try await scene.ask(.accounts(.init(expecting: accounts.revision, kind: .setEnabled(used, false))))
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Again"))) == .refused(.accountUnavailable))
        #expect(cli.prompts.count == 1)
    }

    @Test func `full access waits for the person to confirm it`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), now = try await scene.snapshot(chat).selection
        let account = try #require(now.desired?.accountID)
        let full = ChatDTO.Selection(accountID: account, permission: .fullAccess)
        #expect(try await scene.ask(.select(
            chat, full, operation: UUID(), expecting: now.revision, isFullAccessConfirmed: false
        )) == .refused(.confirmationRequired))
        guard case .selection(let chosen) = try await scene.ask(.select(
            chat, full, operation: UUID(), expecting: now.revision, isFullAccessConfirmed: true
        )) else { return #expect(Bool(false)) }
        #expect(chosen.desired?.permission == .fullAccess && chosen.status == .pending)
        // This version has no proof of it.
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) == .refused(.unsupported))
    }

    private func choose(_ selection: ChatDTO.Selection, over old: ChatDTO.SelectionState, _ chat: ChatDTO.Reference, _ id: UUID = UUID()) -> ChatRequest {
        .select(chat, selection, operation: id, expecting: old.revision, isFullAccessConfirmed: true)
    }

    @Test func `another choice waits for the turn, also while the CLI is still opening`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), now = try await scene.snapshot(chat).selection
        scene.runtime.behave { $0.staysSilent = true }
        let other = choose(.init(accountID: try #require(now.desired?.accountID), permission: .acceptEdits), over: now, chat)
        guard case .sent = try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(await scene.until { scene.runtime.clis.first?.lines.contains { $0.contains("start") } == true })
        #expect(try await scene.ask(other) == .refused(.turnActive))
        let cli = try #require(scene.runtime.clis.first)
        cli.open()
        #expect(await scene.until { cli.prompts == ["Hello"] })
        cli.accept()
        #expect(try await scene.until { try await scene.state(chat) == .running })
        #expect(try await scene.ask(other) == .refused(.turnActive))
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        #expect(!cli.hasEnded && scene.runtime.clis.count == 1)
        guard case .selection(let chosen) = try await scene.ask(other) else { return #expect(Bool(false)) }
        #expect(chosen.desired?.permission == .acceptEdits)
        #expect(await scene.until { cli.hasEnded })
    }

    @Test func `a choice that could not be saved changes nothing, and can be made again`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), folder = scene.url(chat, "")
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        let now = try await scene.snapshot(chat).selection, saved = try scene.saved(chat)
        #expect(now.status == .confirmed)
        let other = choose(.init(accountID: try #require(now.desired?.accountID), permission: .acceptEdits), over: now, chat)
        // Somebody who can write anywhere does not see this.
        guard getuid() != 0 else { return }
        #expect(chmod(folder.path, 0o500) == 0)
        defer { chmod(folder.path, 0o700) }
        #expect(try await scene.ask(other) == .refused(.storageFailed))
        #expect(try await scene.snapshot(chat).selection == now)
        #expect(!scene.screen.updates.contains { if case .selection(let told) = $0.change { told.desired != now.desired } else { false } })
        #expect(chmod(folder.path, 0o700) == 0)
        #expect(try await scene.until { try await !scene.snapshot(chat).isStorageFailing })
        #expect(try scene.saved(chat).record.permissionMode == saved.record.permissionMode)
        // The same process, which still has what the person chose before.
        let (_, again) = try await scene.send("Again", to: chat)
        #expect(again === cli)
        cli.accept()
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        guard case .selection(let chosen) = try await scene.ask(other) else { return #expect(Bool(false)) }
        #expect(chosen.desired?.permission == .acceptEdits && chosen.revision != now.revision)
        #expect(try scene.saved(chat).record.permissionMode == .acceptEdits)
        #expect(scene.store.readSession(ChatSessionFile.self, of: chat.id, in: scene.project).value?.desired?.permission == .acceptEdits)
        // The answer was lost.
        guard case .selection(let repeated) = try await scene.ask(other) else { return #expect(Bool(false)) }
        #expect(repeated.revision == chosen.revision && repeated.desired == chosen.desired)
    }

    @Test func `a choice is refused over something on the disk that is not here`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), now = try await scene.snapshot(chat).selection
        var other = try scene.saved(chat)
        _ = try other.send(ChatDraft(chatID: chat.id, text: "Elsewhere", updatedAt: Date()), at: Date()) { _ in nil }
        try scene.store.save(&other)
        let choice = choose(.init(accountID: try #require(now.desired?.accountID), permission: .acceptEdits), over: now, chat)
        #expect(try await scene.ask(choice) == .refused(.storageFailed))
        #expect(try await scene.snapshot(chat).selection == now)
        #expect(try scene.saved(chat) == other)
    }

    @Test func `a CLI that leaves what was chosen gets nothing else`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(.antigravity)
        let (_, first) = try await scene.send("Hello", to: chat)
        first.completePrompt()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        // This one has a process for each turn, so one that is open with nothing to do was resumed.
        #expect(try await scene.ask(.resume(chat)) == .done)
        #expect(try await scene.until { try await scene.snapshot(chat).connection == .ready })
        #expect(try await scene.snapshot(chat).selection.status == .confirmed)
        let resumed = try #require(scene.runtime.clis.last)
        #expect(resumed !== first)
        resumed.changeMode(to: "accept-edits")
        #expect(await scene.until { resumed.hasEnded })
        #expect(try await scene.until { try await scene.snapshot(chat).selection.status == .pending })
        #expect(try await scene.snapshot(chat).connection == .closed)
        #expect(try await scene.state(chat) == .completed)
    }

    @Test func `a CLI that leaves what was chosen in the middle of a turn leaves a doubt`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(.antigravity)
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.changeMode(to: "accept-edits")
        #expect(try await scene.until { try await scene.state(chat) == .unknown })
        #expect(await scene.until { cli.hasEnded })
        #expect(try await scene.snapshot(chat).selection.status != .confirmed)
    }

    @Test func `a CLI that says too much before it is in hands is stopped`() async throws {
        var timing = ChatScene.timing
        timing.opening = .seconds(60)
        timing.processBacklog = 64 << 10
        let scene = try ChatScene(timing: timing), chat = try await scene.chat()
        scene.runtime.behave { $0.flood = 65 << 10 }
        guard case .sent = try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(await scene.until { scene.runtime.clis.first?.hasEnded == true })
        #expect(try await scene.until { try await scene.state(chat) == .failed })
        #expect(scene.runtime.clis.first?.prompts.isEmpty == true)
    }

    // MARK: Stopping and questions

    @Test func `a stop waits for the CLI to confirm it`() async throws {
        let scene = try ChatScene(timing: ChatScene.patientTiming), chat = try await scene.chat()
        let (receipt, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        #expect(try await scene.until { try await scene.state(chat) == .running })
        #expect(try await scene.ask(.interrupt(chat, turn: UUID())) == .refused(.unknownTurn))
        #expect(try await scene.ask(.interrupt(chat, turn: receipt.turnID)) == .done)
        #expect(try await scene.ask(.interrupt(chat, turn: receipt.turnID)) == .done)
        #expect(await scene.until { cli.lines.contains { $0.contains("interrupt") } })
        #expect(cli.lines.filter { $0.contains("interrupt") }.count == 1)
        #expect(try await scene.snapshot(chat).turn?.isStopping == true)
        cli.complete("interrupted")
        #expect(try await scene.until { try await scene.state(chat) == .interrupted })
        #expect(try await scene.snapshot(chat).turn?.isStopping == false)
    }

    @Test func `a stop that nobody confirms ends the process, and leaves a doubt`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (receipt, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        #expect(try await scene.until { try await scene.state(chat) == .running })
        #expect(try await scene.ask(.interrupt(chat, turn: receipt.turnID)) == .done)
        #expect(try await scene.until { try await scene.state(chat) == .unknown })
        #expect(await scene.until { cli.hasEnded })
    }

    @Test func `a stop before the CLI opened sends nothing`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        scene.runtime.behave { $0.staysSilent = true }
        guard case .sent(let receipt) = try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(await scene.until { scene.runtime.clis.count == 1 })
        #expect(try await scene.ask(.interrupt(chat, turn: receipt.turnID)) == .done)
        #expect(try await scene.until { try await scene.state(chat) == .failed })
        #expect(scene.runtime.clis[0].prompts.isEmpty)
    }

    @Test func `an answer is saved before it goes, and only the first one counts`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (receipt, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.ask()
        #expect(try await scene.until { try await scene.snapshot(chat).questions.count == 1 })
        let question = try #require(try await scene.snapshot(chat).questions.first)
        #expect(question.command == "echo fixture" && question.options.map(\.id) == ["accept", "cancel"])
        func answer(_ option: String, _ id: UUID? = nil) -> ChatRequest {
            .permissionReply(chat, turn: receipt.turnID, question: id ?? question.id, option: option)
        }
        #expect(try await scene.ask(answer("accept", UUID())) == .refused(.unknownQuestion))
        #expect(try await scene.ask(answer("other")) == .refused(.invalid))
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "More"))) == .refused(.turnActive))
        #expect(try await scene.ask(answer("accept")) == .answered(nil))
        let saved = scene.store.readSession(ChatSessionFile.self, of: chat.id, in: scene.project).value?.reply
        #expect(saved == .init(turnID: receipt.turnID, questionID: question.id, optionID: "accept"))
        #expect(try await scene.ask(answer("accept")) == .answered(nil))
        #expect(try await scene.ask(answer("cancel")) == .refused(.conflict))
        #expect(await scene.until { cli.lines.contains { $0.contains("decision") } })
        #expect(cli.lines.filter { $0.contains("decision") }.count == 1)
        cli.confirmAnswer()
        #expect(try await scene.until { try await scene.snapshot(chat).questions.isEmpty })
        #expect(try await scene.ask(answer("accept")) == .answered(.confirmed))
        #expect(try await scene.ask(answer("cancel")) == .refused(.conflict))
    }

    @Test func `a question goes on without a window, and ends with its CLI`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        scene.screen.window.close()
        cli.ask()
        let later = FakeChatWindow()
        #expect(try await scene.until { try await scene.snapshot(chat, on: later).questions.count == 1 })
        #expect(!cli.hasEnded)
        cli.end()
        #expect(await scene.until { later.updates.contains { if case .questionSettled(_, .expired) = $0.change { true } else { false } } })
        #expect(try await scene.snapshot(chat, on: later).questions.isEmpty)
    }

    // MARK: Windows

    @Test func `a window that falls behind hears it once, and gets the whole state when it asks`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.startText()
        let slow = FakeChatWindow()
        _ = try await scene.snapshot(chat, on: slow)
        _ = try await scene.snapshot(chat)
        slow.queued = 64 << 20
        for _ in 0..<100 { cli.stream("x") }
        func pieces(_ screen: FakeChatWindow) -> Int { screen.updates.filter { if case .text = $0.change { true } else { false } }.count }
        #expect(await scene.until { pieces(scene.screen) == 100 })
        #expect(slow.updates.filter { $0.change == .resync }.count == 1)
        #expect(slow.updates.last?.change == .resync && pieces(slow) == 0)
        slow.queued = 0
        #expect(try await scene.snapshot(chat, on: slow).live.first?.text == String(repeating: "x", count: 100))
        cli.stream("y")
        #expect(await scene.until { pieces(slow) == 1 })
    }

    @Test func `an update that a window could not take becomes a request to read again`() async throws {
        #expect(ChatTiming().updateBytes == Frame.serviceToWindowLimit)
        var timing = ChatScene.timing
        timing.updateBytes = 4 << 10
        let scene = try ChatScene(timing: timing), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        _ = try await scene.snapshot(chat)
        cli.accept()
        cli.startText()
        #expect(try await scene.until { try await scene.state(chat) == .running })
        let text = String(repeating: "x", count: 4 << 10)
        cli.stream(text)
        #expect(await scene.until { scene.screen.updates.last?.change == .resync })
        #expect(scene.screen.updates.filter { $0.change == .resync }.count == 1)
        #expect(!scene.screen.updates.contains { if case .text = $0.change { true } else { false } })
        #expect(try await scene.snapshot(chat).live.map(\.text) == [text])
        #expect(!cli.hasEnded)
    }

    @Test func `a window that closes while its state is read gets nothing`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), leaving = FakeChatWindow()
        scene.runtime.whenLooking { leaving.window.close() }
        await scene.desk.respond(.attach(chat), leaving.nextNumber(), leaving.window)
        #expect(!leaving.window.isOpen && leaving.isEmpty)
    }

    @Test func `a window that left hears nothing, and the chat goes on`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        #expect(try await scene.ask(.detach(chat)) == .done)
        let heard = scene.screen.updates.count
        cli.accept()
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        #expect(scene.screen.updates.count == heard)
    }

    @Test func `pages go back to the first message without repeating any`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        for number in 0..<30 { cli.startText("m-\(number)"); cli.endText("Text \(number)", "m-\(number)") }
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        var before: UInt64?, seen: [UInt64] = [], pages = 0
        repeat {
            guard case .page(let page) = try await scene.ask(.page(chat, before: before, limit: 7, parent: nil)) else { return #expect(Bool(false)) }
            seen = page.entries.map(\.sequence) + seen
            before = page.hasMore ? page.entries.first?.sequence : nil
            pages += 1
        } while before != nil && pages < 20
        #expect(pages == 5 && seen.count == 31 && seen == seen.sorted() && Set(seen).count == 31)
        #expect(try await scene.ask(.page(chat, before: nil, limit: 7, parent: UUID())) == .refused(.invalid))
    }

    @Test func `through a socket, the updates come after the state that they change`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (windowSide, serviceSide) = try socketPair()
        let channel = Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit)
        let window = ChatWindow(send: { channel.send($0) }, queuedBytes: { channel.queuedBytes })
        let serving = Task { [desk = scene.desk] in
            while let frame = try? await channel.next(), let call = try? Message.readCall(frame.body) {
                guard case .chat(let request) = call.request else { continue }
                Task { await desk.respond(request, call.n, window) }
            }
            window.close()
        }
        let heard = Mutex<[ChatDTO.Update]>([]), first = Mutex<UInt64?>(nil)
        let client = NexoClient(channel: Channel(descriptor: windowSide, inputLimit: Frame.serviceToWindowLimit)) { notice in
            if case .event(.chatUpdate(let update)) = notice { heard.withLock { $0.append(update) } }
        }
        let reply = try await client.chat(.attach(chat)) { reply in
            if case .snapshot(let snapshot) = reply { first.withLock { $0 = snapshot.revision } }
        }
        guard case .snapshot(let snapshot) = reply else { return #expect(Bool(false)) }
        guard case .sent = try await client.chat(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(await scene.until { scene.runtime.clis.first?.prompts.count == 1 })
        scene.runtime.clis[0].accept()
        scene.runtime.clis[0].complete()
        #expect(await scene.until { heard.withLock { $0 }.contains { if case .turn(let turn) = $0.change { turn.state == .completed } else { false } } })
        let updates = heard.withLock { $0 }
        #expect(first.withLock { $0 } == snapshot.revision && updates.allSatisfy { $0.epoch == snapshot.epoch && $0.chat == chat.id })
        #expect(updates.map(\.revision) == (1...UInt64(updates.count)).map { snapshot.revision + $0 })
        channel.close()
        await serving.value
        #expect(!window.isOpen)
    }

    // MARK: Places

    @Test func `a chat opens only in what the person registered`() async throws {
        let scene = try ChatScene()
        func open(_ place: ChatDTO.Place, _ id: UUID = UUID(), _ provider: ChatDTO.Provider = .codex) async throws -> ChatReply {
            try await scene.ask(.open(id: id, place: place, provider: provider))
        }
        #expect(try await open(.project(UUID(), worktree: nil)) == .refused(.placeUnavailable))
        #expect(try await open(.project(scene.project, worktree: "feat@1.2")) == .refused(.placeUnavailable))
        #expect(try await open(.project(ChatPlaces.noProject, worktree: nil)) == .refused(.invalid))
        let id = UUID(), place = ChatDTO.Place.project(scene.project, worktree: nil)
        guard case .chat(let chat) = try await open(place, id) else { return #expect(Bool(false)) }
        #expect(try await open(place, id) == .chat(chat))
        #expect(try await open(place, id, .claudeCode) == .refused(.conflict))
        #expect(try scene.saved(chat.chat).record.worktreePath == scene.folder.path)
        try scene.register("/fixture")
        #expect(try await open(place) == .refused(.placeUnavailable))
        guard case .list(let list) = try await scene.ask(.list(project: scene.project, after: nil)) else { return #expect(Bool(false)) }
        #expect(list.chats == [chat] && list.next == nil)
    }

    @Test(arguments: ["/fixture/home", "/fixture", "/"])
    func `the home folder and what is above it are no place for an agent`(_ path: String) async throws {
        let home = try newFolder("chat-home")
        let inside = home.appending(path: "fixture/home"), scene = try ChatScene()
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let places = ChatPlaces(
            service: scene.service, home: inside.path, readWorktrees: { _ in .noRepository }, checkWorktree: { _, _ in true }
        )
        try scene.register(path == "/" ? "/" : home.path + path)
        #expect(await places.folder(of: scene.project, worktree: nil) == nil)
        let project = inside.appending(path: "code")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try scene.register(project.path)
        #expect(await places.folder(of: scene.project, worktree: nil)?.path == project.path)
    }

    @Test func `a worktree is found by what it is, and checked again`() async throws {
        let tree = try newFolder("chat-tree")
        let report = WorktreeReport.repository([
            Worktree(path: tree.path, branch: "feat", commit: String(repeating: "0a", count: 20), identity: "feat@1.2"),
        ], .complete)
        let scene = try ChatScene(worktrees: report), place = ChatDTO.Place.project(scene.project, worktree: "feat@1.2")
        let chat = try await scene.chat(place: place)
        let (_, cli) = try await scene.send("Hello", to: chat)
        #expect(cli.launch.directory == tree.path)
        #expect(try await scene.ask(.open(id: UUID(), place: .project(scene.project, worktree: "other@3"), provider: .codex)) == .refused(.placeUnavailable))
        // Somebody else is in its place by now.
        let changed = try ChatScene(worktrees: report, isStill: false)
        #expect(try await changed.ask(.open(id: UUID(), place: .project(changed.project, worktree: "feat@1.2"), provider: .codex)) == .refused(.placeUnavailable))
    }

    @Test func `a folder that became a link, or went somewhere else, gets no message`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let other = scene.base.appending(path: "other")
        try FileManager.default.moveItem(at: scene.folder, to: other)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) == .refused(.placeUnavailable))
        try FileManager.default.createSymbolicLink(at: scene.folder, withDestinationURL: other)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) == .refused(.placeUnavailable))
        try scene.register(other.path)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) == .refused(.placeUnavailable))
        #expect(scene.runtime.clis.isEmpty)
        #expect(try scene.saved(chat).turns.isEmpty)
    }

    @Test func `the process is told which folder was checked`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        var info = stat()
        #expect(stat(scene.folder.path, &info) == 0)
        let checked = ChatLaunch.DirectoryIdentity(info)
        // Another one comes to the same path after the last look of the service. The keeper finds it by this.
        scene.runtime.beforeStart { [folder = scene.folder, base = scene.base] in
            try? FileManager.default.moveItem(at: folder, to: base.appending(path: "moved"))
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let (_, cli) = try await scene.send("Hello", to: chat)
        #expect(cli.launch.directoryIdentity == checked)
        #expect(stat(scene.folder.path, &info) == 0 && ChatLaunch.DirectoryIdentity(info) != checked)
    }

    @Test func `a chat without a project has a closed folder of its own from the first message`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(place: .noProject)
        #expect(chat.project == nil)
        let folder = scene.service.appending(path: "chat-folders/\(chat.id.uuidString.lowercased())")
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let (_, cli) = try await scene.send("Hello", to: chat)
        var info = stat()
        #expect(lstat(folder.path, &info) == 0 && info.st_mode & 0o7777 == 0o700)
        #expect(cli.launch.directory == folder.path)
        guard case .list(let list) = try await scene.ask(.list(project: nil, after: nil)) else { return #expect(Bool(false)) }
        #expect(list.chats.map(\.chat) == [chat])
        guard case .list(let ofProject) = try await scene.ask(.list(project: scene.project, after: nil)) else { return #expect(Bool(false)) }
        #expect(ofProject.chats.isEmpty)
    }

    @Test func `a chat without a project stays out of repositories, and of a link`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(place: .noProject), other = try await scene.chat(place: .noProject)
        let folders = scene.service.appending(path: "chat-folders")
        try FileManager.default.createDirectory(at: folders, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: folders.appending(path: chat.id.uuidString.lowercased()), withDestinationURL: scene.folder
        )
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) == .refused(.placeUnavailable))
        try FileManager.default.createDirectory(at: scene.base.appending(path: ".git"), withIntermediateDirectories: true)
        #expect(try await scene.ask(.send(other, ChatDTO.Draft(text: "Hello"))) == .refused(.placeUnavailable))
        #expect(!FileManager.default.fileExists(atPath: folders.appending(path: other.id.uuidString.lowercased()).path))
        #expect(scene.runtime.clis.isEmpty)
    }

    // MARK: Mentions

    private func mention(_ path: String, isFolder: Bool = false) -> ChatDTO.Draft {
        ChatDTO.Draft(text: "Look", mentions: [.init(target: .path(path, isFolder: isFolder), utf16Offset: 4)])
    }

    @Test func `a mentioned file and folder go as data, by the name that the disk has`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        try scene.file("Sources/<b> & \"c\".swift")
        try scene.file("empty.txt", "")
        let both = ChatDTO.Draft(text: "Look", mentions: [
            .init(target: .path("Sources/<b> & \"c\".swift", isFolder: false), utf16Offset: 4),
            .init(target: .path("Sources", isFolder: true), utf16Offset: 0),
            .init(target: .path("empty.txt", isFolder: false), utf16Offset: 0),
        ])
        guard case .sent = try await scene.ask(.send(chat, both)) else { return #expect(Bool(false)) }
        #expect(await scene.until { scene.runtime.clis.first?.prompts.count == 1 })
        let prompt = try #require(scene.runtime.clis.first?.prompts.first)
        #expect(prompt.hasPrefix("Look\n\n<nexo-mentions>\n["))
        #expect(prompt.components(separatedBy: "<").count == 3)
        let json = try #require(prompt.split(separator: "\n").first { $0.hasPrefix("[") })
        let items = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        #expect(items.map { $0["path"] as? String } == ["Sources/<b> & \"c\".swift", "Sources", "empty.txt"])
        #expect(items.map { $0["kind"] as? String } == ["file", "folder", "file"])
    }

    @Test func `what is gone, a link, a secret or something else is not mentioned, and nothing is sent`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        try scene.file("real/file.txt")
        try scene.file(".env", "KEY=1")
        let marker = "\n-----BEGIN " + "RSA PRIVATE KEY-----\n"
        try scene.file("notes.txt", "begin" + marker)
        try scene.file("late.txt", String(repeating: "x", count: 1 << 20) + marker)
        let outside = scene.base.appending(path: "outside.txt")
        try Data("x".utf8).write(to: outside)
        let links = [("link.txt", outside), ("inner.txt", scene.folder.appending(path: "real/file.txt")), ("folder", scene.folder.appending(path: "real"))]
        for (name, target) in links {
            try FileManager.default.createSymbolicLink(at: scene.folder.appending(path: name), withDestinationURL: target)
        }
        #expect(mkfifo(scene.folder.appending(path: "pipe").path, 0o600) == 0)
        let refused = [
            mention("gone.txt"), mention("link.txt"), mention("inner.txt"), mention("folder", isFolder: true), mention("folder/file.txt"),
            mention(".env"), mention("notes.txt"), mention("late.txt"), mention("pipe"), mention("real"),
            mention("real/file.txt", isFolder: true), mention("real/File.txt"),
        ]
        for draft in refused { #expect(try await scene.ask(.send(chat, draft)) == .refused(.mentionUnavailable), "\(draft.mentions)") }
        for path in ["../outside.txt", "/etc/hosts", "real//file.txt", "~/x", "./real"] {
            #expect(try await scene.ask(.send(chat, mention(path))) == .refused(.invalid))
        }
        #expect(try scene.saved(chat).turns.isEmpty && scene.runtime.clis.isEmpty)
        try FileManager.default.removeItem(at: scene.folder.appending(path: "real/file.txt"))
        #expect(try await scene.ask(.send(chat, mention("real/file.txt"))) == .refused(.mentionUnavailable))
    }

    @Test func `a mentioned chat goes as far as the disk has it`() async throws {
        let scene = try ChatScene(), account = try await scene.account()
        let other = try await scene.chat(account: account), chat = try await scene.chat(account: account)
        let (_, cli) = try await scene.send("Hello", to: other)
        cli.accept()
        cli.complete()
        #expect(try await scene.until { try await scene.state(other) == .completed })
        func draft(_ target: ChatDTO.Reference) -> ChatDTO.Draft {
            ChatDTO.Draft(text: "As there", mentions: [.init(target: .chat(target, title: "Old title"), utf16Offset: 0)])
        }
        #expect(try await scene.ask(.send(chat, draft(.init(id: UUID(), project: scene.project)))) == .refused(.mentionUnavailable))
        #expect(try await scene.ask(.send(chat, draft(.init(id: other.id, project: nil)))) == .refused(.mentionUnavailable))
        #expect(try await scene.ask(.send(chat, draft(chat))) == .refused(.mentionUnavailable))
        guard case .sent = try await scene.ask(.send(chat, draft(other))) else { return #expect(Bool(false)) }
        guard case .message(let message)? = try scene.saved(chat).turns.first?.entries.first?.item, case .chat(let sent)? = message.mentions.first?.target
        else { return #expect(Bool(false)) }
        #expect(sent.throughSequence == (try scene.saved(other).point?.sequence) && sent.snapshotTitle == "Hello")
    }

    // MARK: Attachments

    @Test func `an attachment is copied within the limits, and not sent without proof`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let image = scene.base.appending(path: "image.png"), large = scene.base.appending(path: "large.png")
        try Data("png".utf8).write(to: image)
        #expect(FileManager.default.createFile(atPath: large.path, contents: nil))
        #expect(truncate(large.path, (32 << 20) + 1) == 0)
        #expect(try await scene.ask(.attachFile(chat, path: large.path, mediaType: "image/png")) == .refused(.fileTooLarge))
        #expect(try await scene.ask(.attachFile(chat, path: scene.base.path + "/gone.png", mediaType: "image/png")) == .refused(.fileUnavailable))
        let link = scene.base.appending(path: "link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: image)
        #expect(try await scene.ask(.attachFile(chat, path: link.path, mediaType: "image/png")) == .refused(.fileUnavailable))
        #expect(try await scene.ask(.attachFile(chat, path: image.path, mediaType: "png")) == .refused(.invalid))
        guard case .attached(let copy) = try await scene.ask(.attachFile(chat, path: image.path, mediaType: "image/png")) else {
            return #expect(Bool(false))
        }
        #expect(copy.name == "image.png" && copy.sizeBytes == 3 && copy.kind == .image)
        let before = try await scene.snapshot(chat), draft = ChatDTO.Draft(text: "Look", attachments: [copy])
        #expect(!before.capabilities.takesAttachments)
        guard case .draftSaved = try await scene.ask(.saveDraft(chat, draft, expecting: before.draft.revision)) else { return #expect(Bool(false)) }
        #expect(try await scene.ask(.send(chat, draft)) == .refused(.attachmentUnsupported))
        #expect(try scene.saved(chat).turns.isEmpty && scene.runtime.clis.isEmpty)
        #expect(try await scene.snapshot(chat).draft.draft == draft)
    }

    // MARK: Draft and title

    @Test func `a draft is kept by the last window that saw it, and leaves with its message`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let first = try await scene.snapshot(chat).draft, draft = ChatDTO.Draft(text: "Hello")
        #expect(first.draft == nil)
        guard case .draftSaved(let revision) = try await scene.ask(.saveDraft(chat, draft, expecting: first.revision)) else { return #expect(Bool(false)) }
        #expect(try await scene.ask(.saveDraft(chat, ChatDTO.Draft(text: "Old"), expecting: first.revision)) == .refused(.outdated))
        #expect(try await scene.snapshot(chat, scene.nextDesk()).draft.draft == draft)
        #expect(try await scene.snapshot(chat).draft == .init(revision: revision, draft: draft))
        try await scene.send("Hello", to: chat, id: draft.id)
        let after = try await scene.snapshot(chat).draft
        #expect(after.draft == nil && after.revision != revision)
        #expect(try await scene.ask(.saveDraft(chat, draft, expecting: after.revision)) == .refused(.alreadySent))
        #expect(!FileManager.default.fileExists(atPath: scene.url(chat, "draft.json").path))
    }

    @Test func `the title of the person stays, whatever is said first`() async throws {
        let scene = try ChatScene(), account = try await scene.account()
        let named = try await scene.chat(account: account), other = try await scene.chat(account: account)
        #expect(try await scene.ask(.rename(named, title: " \n ")) == .refused(.invalid))
        guard case .chat(let renamed) = try await scene.ask(.rename(named, title: "  My\nfilters ")) else { return #expect(Bool(false)) }
        #expect(renamed.title == "My filters" && renamed.isTitleManual)
        try await scene.send("Find the blue circle", to: named)
        #expect(try await scene.snapshot(named).summary.title == "My filters")
        #expect(try scene.saved(named).record.title == "My filters")
        try await scene.send("\n\n  " + String(repeating: "word ", count: 40), to: other)
        let title = try await scene.snapshot(other).summary.title
        #expect(title.hasPrefix("word word") && title.hasSuffix("…") && title.count <= 60)
        _ = try await scene.ask(.rename(other, title: "After"))
        var late = try scene.saved(other).record
        #expect(!late.suggest(title: "Late") && late.title == "After")
    }

    // MARK: Disk

    @Test func `when the file is damaged under a live chat, nothing of either is lost`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        #expect(try await scene.until { try scene.saved(chat).turns.last?.turn.state == .running })
        let damaged = Data("damaged".utf8)
        try damaged.write(to: scene.url(chat, "chat.json"))
        cli.startText()
        cli.endText("Blue circle.")
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        #expect(try scene.saved(chat).entries().count == 2)
        #expect(try await !scene.snapshot(chat).isStorageFailing)
        #expect(try Data(contentsOf: scene.url(chat, "chat.json.corrupted")) == damaged)
    }

    @Test func `a title that somebody else wrote is kept`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        var other = try scene.saved(chat)
        other.update { $0.rename("From elsewhere") }
        try scene.store.save(&other)
        cli.accept()
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        let saved = try scene.saved(chat)
        #expect(saved.record.title == "From elsewhere" && saved.turns.last?.turn.state == .completed)
    }

    @Test func `with something on the disk that is not here, nothing new is sent and nothing is written over it`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        var other = try scene.saved(chat)
        _ = try other.send(ChatDraft(chatID: chat.id, text: "Elsewhere", updatedAt: Date()), at: Date()) { _ in nil }
        try scene.store.save(&other)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "More"))) == .refused(.storageFailed))
        #expect(try await scene.snapshot(chat).isStorageFailing)
        #expect(cli.prompts.count == 1)
        #expect(try scene.saved(chat) == other)
    }

    @Test func `a message that could not be saved is not sent, and the chat goes on once the disk does`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), folder = scene.url(chat, "")
        #expect(chmod(folder.path, 0o500) == 0)
        defer { chmod(folder.path, 0o700) }
        // Somebody who can write anywhere does not see this.
        guard getuid() != 0 else { return }
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) == .refused(.storageFailed))
        #expect(try await scene.snapshot(chat).turn == nil)
        #expect(scene.runtime.clis.isEmpty)
        #expect(chmod(folder.path, 0o700) == 0)
        #expect(try await scene.until { try await !scene.snapshot(chat).isStorageFailing })
        let (_, cli) = try await scene.send("Hello", to: chat)
        #expect(cli.prompts == ["Hello"])
        #expect(try scene.saved(chat).turns.count == 1)
    }

    @Test func `a chat that could not be saved when it was read says so from its first answer`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), folder = scene.url(chat, "")
        try await scene.send("Hello", to: chat)
        // Somebody who can write anywhere does not see this.
        guard getuid() != 0 else { return }
        #expect(chmod(folder.path, 0o500) == 0)
        defer { chmod(folder.path, 0o700) }
        let environment = scene.environment()
        guard case .success(let session) = ChatSession.read(ChatKey(chat), in: environment) else { return #expect(Bool(false)) }
        // Before anything else had a turn on it.
        #expect(!session.isDisposable)
        let runtime = FakeChatRuntime(), next = scene.nextDesk(runtime)
        let first = try await scene.snapshot(chat, next, on: FakeChatWindow())
        #expect(first.isStorageFailing && first.turn?.state == .unknown)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "More")), next) == .refused(.storageFailed))
        #expect(try await scene.ask(.resume(chat), next) != .done)
        #expect(runtime.clis.isEmpty)
        #expect(chmod(folder.path, 0o700) == 0)
        #expect(try await scene.until { try await !scene.snapshot(chat, next, on: FakeChatWindow()).isStorageFailing })
        #expect(try scene.saved(chat).turns.last?.turn.state == .unknown)
    }

    @Test func `a chat that is gone does not come back`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        #expect(scene.store.remove(chat.id, in: scene.project) == .done)
        #expect(try await scene.ask(.rename(chat, title: "Back")) == .refused(.storageFailed))
        #expect(scene.store.read(chat.id, in: scene.project) == .missing)
        #expect(try await scene.ask(.attach(.init(id: UUID(), project: scene.project))) == .refused(.unknownChat))
    }
}
