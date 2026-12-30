import CNexoPosix
import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Testing

private let hasSocket: Bool = {
    // On CI it is never skipped.
    if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" { return true }
    let address = ServiceAddress(base: TestFolder.newForSocket())
    defer { try? FileManager.default.removeItem(at: address.base) }
    return !address.refusesSocket
}()

/// The real `nexo-mcp`, in a terminal of the real service, called by a program that stands for an agent.
@Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: hasPTY && hasSocket, "the system refused a PTY or the Unix socket"))
struct HelperInTerminalTests {
    private static let call =
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"previous_context","arguments":{}}}"#
    /// Of the conversation that Claude Code had. The service of the tests writes it in the text, and nothing else shows it.
    private static let conversation = UUID().uuidString.lowercased()

    private let agents: FakeAgents
    /// Where Claude Code keeps its files.
    private let home: String
    private let service: RealService
    private let window: Connection
    private let helper: URL
    private let terminal = TerminalID()

    init() throws {
        agents = try FakeAgents()
        home = try temporaryFolder()
        helper = try #require(builtProgram("nexo-mcp"))
        let (windowSide, serviceSide) = try socketPair()
        service = try RealService(channels: [serviceSide], options: ["--agents", home])
        window = Connection(windowSide)
    }

    private var environment: [String: String] { ["NEXO_HOME": service.base.path] }

    private func open() async throws -> TerminalState {
        _ = try await window.client.request(.list, as: Session.self)
        // Wide, so that no line of an answer is broken.
        let state = try await window.client.request(
            .open(id: terminal, project: UUID(), folder: home, expectedBranch: nil, grid: Grid(columns: 400, rows: 30)),
            as: TerminalState.self
        )
        try await window.attach(terminal)
        try await window.setPrompt(terminal)
        return state
    }

    private func isInFront(_ agent: Agent?) async throws -> Bool {
        try await waitUntil {
            try await window.client.request(.list, as: Session.self).terminals.contains { $0.id == terminal && $0.agent == agent }
        }
    }

    /// Claude Code runs for a while and says which conversation it is in, as the real one does.
    private func runClaude(under shell: pid_t) async throws {
        window.sendInput(terminal, "\(agents.bin)/claude\n")
        try #require(try await isInFront(.claudeCode))
        let jobs = Foreground.jobs(of: shell) ?? []
        try #require(jobs.count == 1)
        let run = try #require(ProcessRecord.read(jobs.first ?? 0)?.run)
        let settings = home + "/.claude", project = settings + "/projects/" + ClaudeSession.projectName(home)
        for folder in [settings + "/sessions", project] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try Data("{}\n".utf8).write(to: URL(filePath: "\(project)/\(Self.conversation).jsonl"))
        let record: [String: Any] = [
            "pid": Int(run.pid), "sessionId": Self.conversation, "cwd": home, "procStart": String(run.seconds),
        ]
        try JSONSerialization.data(withJSONObject: record)
            .write(to: URL(filePath: "\(settings)/sessions/\(run.pid).json"), options: .atomic)
        // The service looks at it every couple of seconds, and tells nobody that it did.
        try await Task.sleep(for: .seconds(7))
        window.sendInput(terminal, "\u{03}")
        try #require(try await isInFront(nil))
    }

    @Test(arguments: [true, false])
    func `the next agent gets the earlier work only with a yes`(allows: Bool) async throws {
        let state = try await open()
        try await runClaude(under: state.pid)

        window.sendInput(terminal, "NEXO_HOME='\(service.base.path)' '\(agents.nativeCodex)' --child '\(helper.path)'\n")
        try #require(try await isInFront(.codex))
        window.sendInput(terminal, Self.call + "\n")
        var asked: HandoffQuestion?
        _ = await waitUntil {
            for case .handoffAsked(let question) in await window.inbox.events { asked = question }
            return asked != nil
        }
        let question = try #require(asked)
        #expect(question.terminal == terminal && question.from == [.claudeCode] && question.to == .codex)
        // Longer than an answer would take to come out by itself.
        try await Task.sleep(for: .milliseconds(500))
        let isEarly = await window.text(terminal).contains(Self.conversation)
        #expect(!isEarly, "it went out before the answer")

        #expect(try await window.client.answer(question, allow: allows))
        if allows {
            #expect(await window.saw(terminal, "claudeCode \(Self.conversation)"), "the text did not arrive")
        } else {
            #expect(await window.saw(terminal, "permitiu o envio"), "the refusal did not arrive")
            let isOut = await window.text(terminal).contains(Self.conversation)
            #expect(!isOut, "it went out with a no")
        }
        window.sendInput(terminal, "\u{03}")
        #expect(try await isInFront(nil))
        withExtendedLifetime(service) {}
    }

    /// The input stays open for a while, because the helper leaves with whoever started it.
    private var asking: String { "(echo '\(Self.call)'; sleep 5) | NEXO_HOME='\(service.base.path)' '\(helper.path)'" }

    @Test func `outside an agent, or outside the terminals, nobody is asked and nothing comes`() async throws {
        let state = try await open()
        try await runClaude(under: state.pid)

        let refusal = "reconheceu este agente"
        let isRefusedInShell = try await window.run(terminal, asking).contains(refusal)
        #expect(isRefusedInShell)
        let outside = try await run("/bin/sh", ["-c", asking])
        #expect(outside.code == 0 && outside.output.contains(refusal))
        let isAsked = await window.inbox.events.contains { if case .handoffAsked = $0 { true } else { false } }
        #expect(!isAsked)
        withExtendedLifetime(service) {}
    }

    @Test func `the helper takes no option, and leaves when its input ends`() async throws {
        for (arguments, code) in [(["--probe"], EX_USAGE), ([], 0)] {
            let process = try ChildProcess(helper, arguments, environment: environment)
            #expect(await waitUntil { process.exitCode() != nil })
            #expect(process.exitCode() == code)
        }
    }
}
