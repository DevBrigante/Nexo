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
    /// Of the conversation that Claude Code had.
    private static let conversation = UUID().uuidString.lowercased()
    /// What the person said in it. Nothing else shows it.
    private static let said = UUID().uuidString.lowercased()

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

    private func open(_ terminal: TerminalID) async throws -> TerminalState {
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

    private func isInFront(_ agent: Agent?, of terminal: TerminalID) async throws -> Bool {
        try await waitUntil {
            try await window.client.request(.list, as: Session.self).terminals.contains { $0.id == terminal && $0.agent == agent }
        }
    }

    /// Claude Code runs for a while and says which conversation it is in, as the real one does.
    private func runClaude(under shell: pid_t) async throws {
        try await startClaude(under: shell, in: Self.conversation, saying: Self.said)
        window.sendInput(terminal, "\u{03}")
        try #require(try await isInFront(nil, of: terminal))
    }

    /// Returns the file it keeps about itself, once the service knows it. Without `said`, nothing was said in the conversation.
    @discardableResult
    private func startClaude(
        under shell: pid_t, in conversation: String, saying said: String?, options: String = ""
    ) async throws -> String {
        window.sendInput(terminal, "'\(agents.bin)/claude' \(options)\n")
        try #require(try await isInFront(.claudeCode, of: terminal))
        let jobs = Foreground.jobs(of: shell) ?? []
        try #require(jobs.count == 1)
        let run = try #require(ProcessRecord.read(jobs.first ?? 0)?.run)
        let settings = home + "/.claude", project = settings + "/projects/" + ClaudeSession.projectName(home)
        for folder in [settings + "/sessions", project] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        if let said {
            let line: [String: Any] = [
                "type": "user", "uuid": UUID().uuidString, "parentUuid": NSNull(), "isSidechain": false, "promptSource": "typed",
                "origin": ["kind": "human"], "message": ["role": "user", "content": said],
            ]
            try JSONSerialization.data(withJSONObject: line).write(to: URL(filePath: "\(project)/\(conversation).jsonl"))
        }
        let record: [String: Any] = [
            "pid": Int(run.pid), "sessionId": conversation, "cwd": home, "procStart": String(run.seconds),
        ]
        let file = "\(settings)/sessions/\(run.pid).json"
        try JSONSerialization.data(withJSONObject: record).write(to: URL(filePath: file), options: .atomic)
        let known = service.base.appending(path: "service/known")
        try #require(await waitUntil { (try? String(contentsOf: known, encoding: .utf8)) == "\(run.pid)\n" })
        return file
    }

    /// The real helper, called by a program that stands for Codex.
    private func runCodex(in terminal: TerminalID) async throws {
        window.sendInput(terminal, "NEXO_HOME='\(service.base.path)' '\(agents.nativeCodex)' --child '\(helper.path)'\n")
        try #require(try await isInFront(.codex, of: terminal))
        window.sendInput(terminal, Self.call + "\n")
    }

    /// Runs the hook as Antigravity does, for each conversation, and leaves what came out of it in a file at the end. Five times for
    /// each one, as in a talk of a few turns, and the first two tell that it began: on a busy Mac, one of them may not be in time. With
    /// `go`, the last conversation is only said once that file is there.
    private func hook(_ conversations: String..., marking end: String, after go: String? = nil) throws -> String {
        let script = "\(home)/\(end).sh", output = "\(home)/\(end).partial"
        let lines = conversations.enumerated().flatMap { place, id in
            let lines = ["SessionStart", "SessionStart", "Stop", "Stop", "Stop"].map { name in
                let event = #"{"hookEventName":"\#(name)","conversationId":"\#(id)","rootConversationId":"\#(id)","cwd":"/"}"#
                return "printf '%s' '\(event)' | '\(helper.path)' antigravity-hook >> '\(output)' 2>&1; echo $? >> '\(output)'"
            }
            let wait = place == conversations.count - 1 ? go.map { ["while [ ! -e '\($0)' ]; do sleep 0.1; done"] } ?? [] : []
            return wait + lines
        }
        let whole = ["export NEXO_HOME='\(service.base.path)'"] + lines + ["mv '\(output)' '\(home)/\(end)'"]
        try Data((whole.joined(separator: "\n") + "\n").utf8).write(to: URL(filePath: script))
        return script
    }

    /// The last conversation that a hook said and a terminal kept. What comes out of the hook is the same when nothing arrived.
    private var heard: String? {
        (try? String(contentsOf: service.base.appending(path: "service/heard"), encoding: .utf8))?.trimmingCharacters(in: .newlines)
    }

    /// An empty answer each time, no error, and nothing else.
    private func hasEnded(_ end: String, times: Int) async -> Bool {
        await waitUntil {
            (try? String(contentsOfFile: "\(home)/\(end)", encoding: .utf8)) == String(repeating: "{}\n0\n", count: times)
        }
    }

    /// As Antigravity keeps it.
    private func write(_ said: String, as id: String) throws {
        let folder = "\(home)/.gemini/antigravity-cli/brain/\(id)/.system_generated/logs"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let line = #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\n\#(said)\n</USER_REQUEST>"}"#
        try Data((line + "\n").utf8).write(to: URL(filePath: folder + "/transcript.jsonl"))
    }

    private func question() async throws -> HandoffQuestion {
        var asked: HandoffQuestion?
        _ = await waitUntil {
            for case .handoffAsked(let question) in await window.inbox.events { asked = question }
            return asked != nil
        }
        return try #require(asked)
    }

    @Test(arguments: [Agent.codex, .claudeCode])
    func `the work of Antigravity goes to the next agent, by what its hook says`(next: Agent) async throws {
        _ = try await open(terminal)
        let before = UUID().uuidString.lowercased(), saidBefore = UUID().uuidString.lowercased()
        try write(saidBefore, as: before)
        try write(Self.said, as: Self.conversation)
        let go = home + "/go", script = try hook(before, Self.conversation, marking: "told", after: go)
        window.sendInput(terminal, "'\(agents.bin)/agy' --hook '\(script)'\n")
        try #require(try await isInFront(.antigravity, of: terminal))
        try #require(await waitUntil { heard == before }, "the first conversation did not arrive")
        try Data().write(to: URL(filePath: go))
        try #require(await hasEnded("told", times: 10))
        try #require(await waitUntil { heard == Self.conversation }, "the second conversation did not arrive")
        window.sendInput(terminal, "\u{03}")
        try #require(try await isInFront(nil, of: terminal))

        let program = next == .codex ? agents.nativeCodex : agents.bin + "/claude"
        window.sendInput(terminal, "NEXO_HOME='\(service.base.path)' '\(program)' --child '\(helper.path)'\n")
        try #require(try await isInFront(next, of: terminal))
        window.sendInput(terminal, Self.call + "\n")
        let question = try await question()
        #expect(question.from == [.antigravity] && question.to == next)
        #expect(try await window.client.answer(question, allow: true))
        #expect(await window.saw(terminal, Self.said), "the text did not arrive")
        let hasOld = await window.text(terminal).contains(saidBefore)
        #expect(!hasOld, "the conversation before the last one went out")
        window.sendInput(terminal, "\u{03}")
        #expect(try await isInFront(nil, of: terminal))
        withExtendedLifetime(service) {}
    }

    @Test func `the hook outside Antigravity changes nothing, and says nothing about it`() async throws {
        let state = try await open(terminal)
        let forged = UUID().uuidString.lowercased(), saidThere = UUID().uuidString.lowercased(), neighbor = TerminalID()
        _ = try await open(neighbor)
        // The other terminal has its own.
        let theirs = UUID().uuidString.lowercased()
        try write(saidThere, as: forged)
        try write(saidThere, as: theirs)
        try write(Self.said, as: Self.conversation)
        window.sendInput(terminal, "'\(agents.bin)/agy' --hook '\(try hook(Self.conversation, marking: "told"))'\n")
        try #require(try await isInFront(.antigravity, of: terminal))
        try #require(await hasEnded("told", times: 5))
        try #require(await waitUntil { heard == Self.conversation }, "the conversation did not arrive")
        // Of the one in another terminal while it runs, from no terminal, from the shell it was in, and then from inside another
        // agent.
        window.sendInput(neighbor, "'\(agents.bin)/agy' --hook '\(try hook(theirs, marking: "neighbor"))'\n")
        try #require(try await isInFront(.antigravity, of: neighbor))
        #expect(await hasEnded("neighbor", times: 5))
        try #require(await waitUntil { heard == theirs }, "the conversation of the other terminal did not arrive")
        window.sendInput(neighbor, "\u{03}")
        #expect(try await isInFront(nil, of: neighbor))
        _ = try await run("/bin/sh", [hook(forged, marking: "outside")])
        #expect(await hasEnded("outside", times: 5))
        window.sendInput(terminal, "\u{03}")
        try #require(try await isInFront(nil, of: terminal))
        window.sendInput(terminal, "sh '\(try hook(forged, marking: "shell"))'\n")
        #expect(await hasEnded("shell", times: 5))
        // Nothing was said in the conversation of this one, and it does not say it again: it would hide the other.
        let go = home + "/go", script = try hook(forged, marking: "inside", after: go)
        let file = try await startClaude(
            under: state.pid, in: UUID().uuidString.lowercased(), saying: nil, options: "--hook '\(script)'"
        )
        try FileManager.default.removeItem(atPath: file)
        try Data().write(to: URL(filePath: go))
        #expect(await hasEnded("inside", times: 5))
        #expect(heard == theirs, "one that is not from Antigravity was kept")
        window.sendInput(terminal, "\u{03}")
        try #require(try await isInFront(nil, of: terminal))

        try await runCodex(in: terminal)
        let question = try await question()
        #expect(question.terminal == terminal && question.from == [.antigravity] && question.to == .codex)
        #expect(try await window.client.answer(question, allow: true))
        #expect(await window.saw(terminal, Self.said), "the text did not arrive")
        let isForged = await window.text(terminal).contains(saidThere)
        #expect(!isForged)
        window.sendInput(terminal, "\u{03}")
        #expect(try await isInFront(nil, of: terminal))
        withExtendedLifetime(service) {}
    }

    @Test func `without a service the hook ends the same way`() async throws {
        let event = #"{"hookEventName":"Stop","conversationId":"\#(Self.conversation)","rootConversationId":"\#(Self.conversation)"}"#
        let hook = "NEXO_HOME='\(home)/nobody' '\(helper.path)' antigravity-hook 2>&1", written = home + "/written"
        for input in ["printf '%s' '\(event)'", "printf '{'"] {
            let result = try await run("/bin/sh", ["-c", "\(input) | \(hook)"])
            #expect(result.code == 0 && result.output == "{}\n")
        }
        // Whoever writes more than what it keeps gets to the end too. On a busy Mac the time may be over before that.
        var isWritten = false
        for _ in 0..<5 where !isWritten {
            let result = try await run("/bin/sh", ["-c", "{ head -c 3000000 /dev/zero; echo $? > '\(written)'; } | \(hook)"])
            #expect(result.code == 0 && result.output == "{}\n")
            isWritten = try String(contentsOfFile: written, encoding: .utf8) == "0\n"
        }
        #expect(isWritten)
    }

    private func hasAsked() async -> Bool {
        await window.inbox.events.contains { if case .handoffAsked = $0 { true } else { false } }
    }

    @Test(arguments: [true, false])
    func `the next agent gets the earlier work only with a yes`(allows: Bool) async throws {
        let state = try await open(terminal)
        try await runClaude(under: state.pid)

        try await runCodex(in: terminal)
        let question = try await question()
        #expect(question.terminal == terminal && question.from == [.claudeCode] && question.to == .codex)
        let isEarly = await window.text(terminal).contains(Self.said)
        #expect(!isEarly, "it went out before the answer")

        #expect(try await window.client.answer(question, allow: allows))
        if allows {
            #expect(await window.saw(terminal, Self.said), "the text did not arrive")
        } else {
            #expect(await window.saw(terminal, "permitiu o envio"), "the refusal did not arrive")
            let isOut = await window.text(terminal).contains(Self.said)
            #expect(!isOut, "it went out with a no")
        }
        window.sendInput(terminal, "\u{03}")
        #expect(try await isInFront(nil, of: terminal))
        withExtendedLifetime(service) {}
    }

    /// The same folder and the same person, and another terminal.
    @Test func `an agent in the terminal next to it gets nothing of this one`() async throws {
        let state = try await open(terminal), neighbor = TerminalID()
        _ = try await open(neighbor)
        try await runClaude(under: state.pid)
        try await runCodex(in: neighbor)
        #expect(await window.saw(neighbor, "conversa de outro agente antes desta neste terminal"), "another answer came")
        let isOut = await window.text(neighbor).contains(Self.said), isAsked = await hasAsked()
        #expect(!isOut && !isAsked)
        window.sendInput(neighbor, "\u{03}")
        #expect(try await isInFront(nil, of: neighbor))
        withExtendedLifetime(service) {}
    }

    /// The input stays open for a while, because the helper leaves with whoever started it.
    private var asking: String { "(echo '\(Self.call)'; sleep 5) | NEXO_HOME='\(service.base.path)' '\(helper.path)'" }

    @Test func `outside an agent, or outside the terminals, nobody is asked and nothing comes`() async throws {
        let state = try await open(terminal)
        try await runClaude(under: state.pid)

        let refusal = "reconheceu este agente"
        let isRefusedInShell = try await window.run(terminal, asking).contains(refusal)
        #expect(isRefusedInShell)
        let outside = try await run("/bin/sh", ["-c", asking])
        #expect(outside.code == 0 && outside.output.contains(refusal))
        let isAsked = await hasAsked()
        #expect(!isAsked)
        withExtendedLifetime(service) {}
    }

    @Test func `the helper takes no option, and leaves when its input ends`() async throws {
        for (arguments, code) in [(["--probe"], EX_USAGE), (["antigravity-hook", "x"], EX_USAGE), ([], 0)] {
            let process = try ChildProcess(helper, arguments, environment: environment)
            #expect(await waitUntil { process.exitCode() != nil })
            #expect(process.exitCode() == code)
        }
    }
}
