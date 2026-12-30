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

private let first = "0198a4c2-1111-7000-8000-0123456789ab", second = "0198a4c2-2222-7000-8000-0123456789ab"

/// The real `nexo codex`, in terminals of the real service, with a program that stands for Codex.
@Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: hasPTY && hasSocket, "the system refused a PTY or the Unix socket"))
final class CodexInTerminalTests {
    private static let call =
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"previous_context","arguments":{}}}"#
    /// What was said in the conversations. Nothing else shows it.
    private let said = UUID().uuidString.lowercased(), saidLater = UUID().uuidString.lowercased()

    private let agents: FakeAgents
    private let home: String
    /// Of the fake Codex. The real one is never in the `PATH` of these terminals.
    private let bin: String, codexHome: String
    private let service: RealService
    private let window: Connection
    private let helper: URL
    private var address: ServiceAddress { ServiceAddress(base: service.base) }

    init() throws {
        agents = try FakeAgents()
        home = try temporaryFolder()
        bin = home + "/fake bin"
        codexHome = home + "/codex"
        let files = FileManager.default
        for folder in [bin, codexHome + "/sessions", codexHome + "/tmp"] {
            try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try files.copyItem(atPath: try #require(builtProgram("fake-codex")).path, toPath: bin + "/codex")
        helper = try #require(builtProgram("nexo-mcp"))
        try #require(builtProgram("nexo-cli") != nil)
        let (windowSide, serviceSide) = try socketPair()
        service = try RealService(channels: [serviceSide], options: ["--agents", home])
        window = Connection(windowSide)
    }

    deinit {
        // Whatever a failed test left.
        for run in log("server") + log("command") + log("reader") where kill(run, 0) == 0 { kill(run, SIGKILL) }
        try? FileManager.default.removeItem(atPath: home)
    }

    // MARK: What the test does

    private func set(_ settings: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: settings).write(to: URL(filePath: bin + "/fake.json"), options: .atomic)
    }

    private var lines: [[String]] {
        let text = (try? String(contentsOfFile: codexHome + "/tmp/log", encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map { $0.split(separator: " ", maxSplits: 2).map(String.init) }
    }

    /// The processes with this part.
    private func log(_ part: String) -> [pid_t] { lines.filter { $0.first == part }.compactMap { $0.count > 1 ? pid_t($0[1]) : nil } }

    /// Who said hello to this server, in order.
    private func hellos(to server: pid_t) -> [String] {
        lines.filter { $0.first == "hello" && $0.last == String(server) }.map { $0[1] }
    }

    @discardableResult private func open(
        _ terminal: TerminalID = TerminalID(), hasCodex: Bool = true, project: UUID = UUID()
    ) async throws -> TerminalID {
        _ = try await window.client.request(.list, as: Session.self)
        _ = try await window.client.request(
            .open(id: terminal, project: project, folder: home, expectedBranch: nil, grid: Grid(columns: 400, rows: 30)),
            as: TerminalState.self
        )
        try await window.attach(terminal)
        try await window.setPrompt(terminal)
        let path = hasCodex ? "PATH='\(bin)':$PATH" : ""
        _ = try await window.run(terminal, "export \(path) CODEX_HOME='\(codexHome)' NEXO_HOME='\(service.base.path)'")
        return terminal
    }

    private func isInFront(_ agent: Agent?, of terminal: TerminalID) async throws -> Bool {
        try await waitUntil {
            try await window.client.request(.list, as: Session.self).terminals.contains { $0.id == terminal && $0.agent == agent }
        }
    }

    private func count(_ mark: String, in terminal: TerminalID) async -> Int {
        await window.text(terminal).components(separatedBy: mark).count - 1
    }

    /// Opens it, and returns when it reads what is typed.
    private func startCodex(in terminal: TerminalID, _ command: String = "nexo codex", isLinked: Bool = true) async throws {
        let mark = isLinked ? "=LINKED=" : "=PLAIN=", before = await count(mark, in: terminal)
        window.sendInput(terminal, command + "\n")
        try #require(await waitUntil { await count(mark, in: terminal) == before + 1 }, "Codex did not open")
        try #require(try await isInFront(.codex, of: terminal))
    }

    /// One thing for the fake Codex to do, until it is done.
    private func codex(_ order: String, in terminal: TerminalID) async throws {
        let mark = "=DONE= \(order.split(separator: " ")[0])", before = await count(mark, in: terminal)
        window.sendInput(terminal, order + "\n")
        let isDone = await waitUntil(.seconds(20)) { await count(mark, in: terminal) == before + 1 }
        try await need(isDone, in: terminal)
    }

    /// Says something in a conversation, and waits until the service knows that it is there.
    private func talk(_ text: String, in id: String, of terminal: TerminalID) async throws {
        try await codex("new \(id)", in: terminal)
        try await codex("say \(text)", in: terminal)
        try await knows(id, in: terminal)
    }

    /// The service knows that this one is on the screen, and that something was said in it.
    private func knows(_ id: String, in terminal: TerminalID) async throws {
        let hasHeard = await waitUntil(.seconds(20)) { isKnown(id) }
        try await need(hasHeard, in: terminal)
    }

    private func isKnown(_ id: String, hasStarted: Bool = true) -> Bool {
        (try? String(contentsOf: service.base.appending(path: "service/codex-known"), encoding: .utf8)) == "\(id) \(hasStarted)\n"
    }

    /// What there is to know when something did not come: what the fake Codex wrote, what the service keeps, and the end of the screen.
    private func evidence(_ terminal: TerminalID) async -> String {
        let known = (try? String(contentsOf: service.base.appending(path: "service/codex-known"), encoding: .utf8)) ?? "none\n"
        let sockets = CodexSocket.all(in: address.codexFolder).map { "\($0.name) \($0.find() == nil ? "lost" : "there")" }
        let log = lines.suffix(30).map { $0.joined(separator: " ") }.joined(separator: "\n")
        return "known: \(known)sockets: \(sockets)\n\(log)\nscreen: \(await window.text(terminal).suffix(600))"
    }

    private struct Missing: Error {}

    private func need(_ isThere: Bool, in terminal: TerminalID) async throws {
        if isThere { return }
        let evidence = await evidence(terminal)
        Issue.record("\(evidence)")
        throw Missing()
    }

    /// What the tool of Nexo gave to Codex. It fails as soon as there is an answer that is not it.
    private func gets(_ text: String, in terminal: TerminalID) async throws {
        let isOver = await waitUntil(.seconds(20)) { log("asked").count == log("answered").count }
        try await need(isOver && lines.last { $0.first == "answered" }?.last == "page", in: terminal)
        try await need(await waitUntil(.seconds(5)) { await window.text(terminal).contains(text) }, in: terminal)
    }

    /// The code of the last command, asked by itself: the shell leaves the rest of a line when a signal ends what it was running.
    private func endedWith(_ code: Int, in terminal: TerminalID) async throws -> Bool {
        try #require(try await isInFront(nil, of: terminal))
        let before = await count("code-\(code)", in: terminal)
        window.sendInput(terminal, "echo code-$?\n")
        return await waitUntil(.seconds(20)) { await count("code-\(code)", in: terminal) == before + 1 }
    }

    private func leaveCodex(_ terminal: TerminalID) async throws {
        window.sendInput(terminal, "exit 0\n")
        try #require(try await isInFront(nil, of: terminal))
    }

    /// Claude Code asks for the earlier work, through the real helper.
    private func askAsClaude(in terminal: TerminalID) async throws {
        window.sendInput(terminal, "'\(agents.bin)/claude' --child '\(helper.path)'\n")
        try #require(try await isInFront(.claudeCode, of: terminal))
        window.sendInput(terminal, Self.call + "\n")
    }

    /// Claude Code runs for a while and says which conversation it is in, as the real one does.
    private func runClaude(in terminal: TerminalID, saying text: String) async throws {
        window.sendInput(terminal, "'\(agents.bin)/claude'\n")
        try #require(try await isInFront(.claudeCode, of: terminal))
        let run = try await write(claude: UUID().uuidString.lowercased(), saying: text, in: terminal)
        let known = service.base.appending(path: "service/known")
        try #require(await waitUntil { (try? String(contentsOf: known, encoding: .utf8)) == "\(run.pid)\n" })
        window.sendInput(terminal, "\u{03}")
        try #require(try await isInFront(nil, of: terminal))
    }

    /// Always in the same conversation, which is its own and goes to nobody.
    private func askAgainAsClaude(in terminal: TerminalID) async throws {
        window.sendInput(terminal, "'\(agents.bin)/claude' --child '\(helper.path)'\n")
        try #require(try await isInFront(.claudeCode, of: terminal))
        _ = try await write(claude: "11111111-2222-3333-4444-555555555555", saying: "olá", in: terminal)
        window.sendInput(terminal, Self.call + "\n")
    }

    /// What Claude Code leaves on the disk.
    private func write(
        claude id: String, saying text: String, in terminal: TerminalID, status: String? = nil
    ) async throws -> ProcessRun {
        let shell = try await shell(of: terminal), run = try #require(ProcessRecord.read(Foreground.jobs(of: shell)?.first ?? 0)?.run)
        let settings = home + "/.claude", project = settings + "/projects/" + ClaudeSession.projectName(home)
        for folder in [settings + "/sessions", project] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        let line: [String: Any] = [
            "type": "user", "uuid": UUID().uuidString, "parentUuid": NSNull(), "isSidechain": false, "promptSource": "typed",
            "origin": ["kind": "human"], "message": ["role": "user", "content": text],
        ]
        try JSONSerialization.data(withJSONObject: line).write(to: URL(filePath: "\(project)/\(id).jsonl"))
        var record: [String: Any] = ["pid": Int(run.pid), "sessionId": id, "cwd": home, "procStart": String(run.seconds)]
        record["status"] = status
        try JSONSerialization.data(withJSONObject: record)
            .write(to: URL(filePath: "\(settings)/sessions/\(run.pid).json"), options: .atomic)
        return run
    }

    private func shell(of terminal: TerminalID) async throws -> pid_t {
        try #require(try await window.client.request(.list, as: Session.self).terminals.first { $0.id == terminal }).pid
    }

    private func question(in terminal: TerminalID) async throws -> HandoffQuestion {
        var asked: HandoffQuestion?
        _ = await waitUntil {
            for case .handoffAsked(let question) in await window.inbox.events where question.terminal == terminal { asked = question }
            return asked != nil
        }
        return try #require(asked)
    }

    private func notices() async -> [CodexNotice] {
        await window.inbox.events.compactMap { if case .codex(let notice) = $0 { notice } else { nil } }
    }

    private func parent(of pid: pid_t) -> pid_t { ProcessRecord.read(pid)?.parent ?? 0 }

    /// No server, nor what it was running, nor who watched over it, nor a file of them.
    private func hasNothingLeft(_ keepers: [pid_t]) async -> Bool {
        await waitUntil(.seconds(30)) {
            let runs = log("server") + log("command") + log("reader") + keepers
            let files = (try? FileManager.default.contentsOfDirectory(atPath: address.codexFolder.path)) ?? []
            // One that the service did not take away still has its number.
            let isLeft = runs.contains { ProcessRecord.read($0) != nil } || log("reader").contains { kill($0, 0) == 0 }
            return !isLeft && files.isEmpty
        }
    }

    // MARK: Opening

    @Test func `the command is the last one in the PATH, and only of the terminals`() async throws {
        let terminal = try await open(hasCodex: false)
        let folder = try await window.run(terminal, "echo ${PATH##*:}; ls -l =nexo | wc -l")
        #expect(folder.contains(service.base.appending(path: "bin").path) && folder.contains("1"))
        // Whatever this Mac has installed, only the folder of Nexo is looked at.
        let missing = try await window.run(terminal, "(PATH=${PATH##*:}; nexo codex); echo code-$?")
        #expect(missing.contains("não foi encontrado neste terminal") && missing.contains("code-127"))
        let usage = try await window.run(terminal, "nexo; echo code-$?; nexo claude; echo code-$?")
        #expect(usage.components(separatedBy: "code-64").count == 3)
        #expect(lines.isEmpty)
    }

    @Test func `what was typed gets to Codex as it was, and its exit code comes back`() async throws {
        let terminal = try await open()
        let typed = #"'a b' -c 'x="é"' '' $'\xff' -- --profile '' 'exec'"#
        let bytes = ["a b", "-c", #"x="é""#, ""].map { Array($0.utf8) } + [[0xFF]] + ["--", "--profile", "", "exec"].map { Array($0.utf8) }
        let hex = bytes.map { $0.map { String(format: "%02x", $0) }.joined() }.joined(separator: ",")
        try await startCodex(in: terminal, "nexo codex \(typed); echo code-$?")
        let linked = try #require(lines.last { $0.first == "interface" })
        #expect(linked[2].hasPrefix("linked [") && linked[2].hasSuffix(",\(hex)]"))
        // The folder of the shell, which the server also starts in.
        #expect(lines.contains { $0.first == "server" && $0[2] == home })
        let keeper = parent(of: try #require(log("server").last))
        window.sendInput(terminal, "exit 7\n")
        #expect(await window.saw(terminal, "code-7"))
        #expect(await hasNothingLeft([keeper]))

        try await startCodex(in: terminal, "nexo codex --profile \(typed)", isLinked: false)
        #expect(await window.text(terminal).contains("Esta opção abre o Codex comum, que não fica ligado ao Nexo."))
        #expect(lines.last { $0.first == "interface" }?[2] == "plain [\(Array("--profile".utf8).map { String(format: "%02x", $0) }.joined()),\(hex)]")
        // The signal gets to it, and the shell sees the same as with Codex by itself. It leaves the rest of the line undone.
        window.sendInput(terminal, "\u{03}")
        #expect(try await endedWith(130, in: terminal))
        for (command, isLinked) in [("codex", false), ("nexo codex", true)] {
            try await startCodex(in: terminal, command, isLinked: isLinked)
            window.sendInput(terminal, "\u{03}")
            #expect(try await endedWith(130, in: terminal), "\(command)")
        }
        #expect(log("server").count == 2)
        #expect(await hasNothingLeft([]))
    }

    @Test func `the plain codex is not touched`() async throws {
        let terminal = try await open()
        let before = try FileManager.default.subpathsOfDirectory(atPath: codexHome).sorted()
        try await startCodex(in: terminal, "codex 'a b'", isLinked: false)
        #expect(lines.map { $0[0] } == ["interface"] && lines[0][2] == "plain [612062]")
        try await leaveCodex(terminal)
        try await startCodex(in: terminal)
        try await leaveCodex(terminal)
        // Only what the fake one writes by itself.
        #expect(try FileManager.default.subpathsOfDirectory(atPath: codexHome).filter { $0 != "tmp/log" }.sorted() == before)
    }

    @Test(arguments: [["version": "0.179.4"], ["version": "1.0.0"], ["lacks": "thread/turns/list"]])
    func `a version that was not checked opens the plain one, and whoever asks about it hears that`(settings: [String: String]) async throws {
        try set(settings)
        let terminal = try await open()
        try await startCodex(in: terminal, isLinked: false)
        let text = await window.text(terminal)
        #expect(text.contains("Esta versão do Codex ainda não foi conferida. Abrindo o Codex comum, que não fica ligado ao Nexo."))
        #expect(await hasNothingLeft([]))
        // Long enough not to be only a command.
        try await Task.sleep(for: AgentTrail.shortest + .seconds(2))
        try await leaveCodex(terminal)
        try await askAsClaude(in: terminal)
        #expect(await waitUntil { await notices() == [.notRecognized(terminal, askedBy: .claudeCode, isChecked: false)] })
        window.sendInput(terminal, "\u{03}")
    }

    /// A wait that ends says nothing of the version, and nothing of it stays in the terminal.
    @Test func `a Codex that does not answer opens the plain one, and is not of a version not checked`() async throws {
        try set(["mute": "yes"])
        let terminal = try await open()
        try await startCodex(in: terminal, isLinked: false)
        let text = await window.text(terminal)
        #expect(text.contains("Não deu para ligar ao Nexo. Abrindo o Codex comum") && !text.contains("ainda não foi conferida"))
        #expect(await hasNothingLeft([]))
        // Before another one is linked, which would clear what this one left.
        try await Task.sleep(for: AgentTrail.shortest + .seconds(2))
        try await leaveCodex(terminal)
        try await askAsClaude(in: terminal)
        #expect(await waitUntil { await notices() == [.notRecognized(terminal, askedBy: .claudeCode, isChecked: true)] })
        window.sendInput(terminal, "\u{03}")
        try #require(try await isInFront(nil, of: terminal))
        try set([:])
        try await startCodex(in: terminal)
        try await leaveCodex(terminal)
    }

    @Test func `a service that is stuck does not keep the person from Codex`() async throws {
        let terminal = try await open(), ready = home + "/ready", go = home + "/go"
        window.sendInput(terminal, "touch '\(ready)'; until [ -e '\(go)' ]; do sleep 0.05; done; nexo codex\n")
        try #require(await waitUntil { FileManager.default.fileExists(atPath: ready) })
        kill(service.pid, SIGSTOP)
        defer { kill(service.pid, SIGCONT) }
        try Data().write(to: URL(filePath: go))
        // The terminal shows nothing meanwhile, and Codex is there all the same.
        #expect(await waitUntil(.seconds(10)) { lines.contains { $0.first == "interface" && $0[2].hasPrefix("plain") } })
        kill(service.pid, SIGCONT)
        #expect(await window.saw(terminal, "=PLAIN="))
        #expect(await window.text(terminal).contains("Não deu para ligar ao Nexo. Abrindo o Codex comum"))
        #expect(log("server").isEmpty)
        try await leaveCodex(terminal)
    }

    @Test func `outside the terminals nobody is linked`() async throws {
        let terminal = try await open()
        try await startCodex(in: terminal)
        let server = try #require(log("server").first), name = try #require(CodexSocket.all(in: address.codexFolder).first).name
        let door = AgentDoorClient(address: address, service: CodeHash.ofFile(try #require(RealService.executable)))
        for request in [CodexRequest.open, .serve(name: name, server: server), .giveUp(name: name), .serve(name: name, server: getpid())] {
            #expect(await door.ask(request, within: .seconds(20)) == .success(.refused(.unrecognized)))
        }
        // From the terminal next to it, with the name of this one.
        let neighbor = try await open()
        _ = try await window.run(neighbor, "nexo keep-codex \(name) '\(bin)/codex' app-server --listen unix://\(home)/none.sock 3>/dev/null; echo done")
        // The first one still is, with its socket.
        #expect(CodexSocket(folder: address.codexFolder, name: name)?.find() != nil)
        try await talk(said, in: first, of: terminal)
        try await leaveCodex(terminal)
        try await askAsClaude(in: terminal)
        #expect(try await question(in: terminal).from == [.codex])
        window.sendInput(terminal, "\u{03}")
    }

    // MARK: What goes from one to the other

    @Test func `Codex gets the work of the agent before it, with a yes`() async throws {
        let terminal = try await open()
        try await runClaude(in: terminal, saying: said)
        try await startCodex(in: terminal)
        window.sendInput(terminal, "ask\n")
        let question = try await question(in: terminal)
        #expect(question.from == [.claudeCode] && question.to == .codex)
        // Without the title there is no proof that the screen is there, and its server hears nothing.
        let server = try #require(log("server").first)
        #expect(hellos(to: server) == ["codex-tui"])
        let isEarly = await window.text(terminal).contains(said)
        #expect(!isEarly)
        #expect(try await window.client.answer(question, allow: true))
        try await gets(said, in: terminal)
        try await leaveCodex(terminal)
        #expect(await notices().isEmpty)
    }

    /// After it left, a server that only reads does it, and can do nothing else.
    @Test func `the last conversation of Codex goes to the next agent, after Codex left`() async throws {
        let terminal = try await open()
        try await startCodex(in: terminal)
        try await talk(said, in: first, of: terminal)
        try await talk(saidLater, in: second, of: terminal)
        try await leaveCodex(terminal)
        #expect(await hasNothingLeft([]))
        try await askAsClaude(in: terminal)
        let question = try await question(in: terminal)
        #expect(question.from == [.codex] && question.to == .claudeCode)
        #expect(try await window.client.answer(question, allow: true))
        #expect(await window.saw(terminal, "Feito."))
        // What was typed for the fake one is on the screen too.
        let counts = await [count(saidLater, in: terminal), count(said, in: terminal)]
        #expect(counts == [2, 1])
        #expect(log("reader").count == 1)
        #expect(await hasNothingLeft([]))
        let tried = Set(lines.compactMap(\.first))
        #expect(tried.isSuperset(of: ["no-config", "wrote-database", "no-network"]), "\(tried)")
        #expect(!FileManager.default.fileExists(atPath: codexHome + "/config.toml"))
        window.sendInput(terminal, "\u{03}")
    }

    @Test func `a Codex that is stopped answers by itself, and two in the same folder do not mix`() async throws {
        let terminal = try await open(), neighbor = try await open()
        try await startCodex(in: terminal)
        try await startCodex(in: neighbor)
        try await talk(said, in: first, of: terminal)
        try await talk(saidLater, in: second, of: neighbor)
        window.sendInput(terminal, "\u{1A}")
        try #require(try await isInFront(nil, of: terminal))
        // Someone else writes the title of the one next to it.
        _ = try await window.run(terminal, "printf '\\e]0;\(second.prefix(29))...\\a'")
        try await askAsClaude(in: terminal)
        let question = try await question(in: terminal)
        #expect(try await window.client.answer(question, allow: true))
        #expect(await window.saw(terminal, "Feito."))
        let counts = await [count(said, in: terminal), count(saidLater, in: terminal)]
        #expect(counts == [2, 0])
        #expect(log("reader").isEmpty)
        // Codex takes the first one as the origin of what the person asks, and Nexo says who it is.
        for server in log("server") {
            let said = hellos(to: server)
            #expect(said.first == "codex-tui" && Set(said) == ["codex-tui", "nexo"], "\(said)")
        }
        for one in [terminal, neighbor] { _ = try await window.client.request(.close(one, evenIfRunning: true), as: CloseResult.self) }
        #expect(await hasNothingLeft([]))
    }

    @Test func `a title of a conversation that its server does not have is a refusal`() async throws {
        let terminal = try await open()
        try await startCodex(in: terminal)
        try await talk(said, in: first, of: terminal)
        let looks = log("loaded").count
        try await codex("title \(second)", in: terminal)
        try #require(await waitUntil { log("loaded").count > looks })
        try await leaveCodex(terminal)
        try await askAsClaude(in: terminal)
        #expect(await waitUntil { await notices() == [.notRecognized(terminal, askedBy: .claudeCode, isChecked: true)] })
        #expect(!lines.contains { $0.count > 2 && $0[2].hasPrefix("full") })
        window.sendInput(terminal, "\u{03}")
    }

    /// All that the window says to do, for two of them: leave Claude Code, `nexo codex resume`, choose, leave, and open Claude Code
    /// again. Nothing is sent before the first one was chosen.
    @Test func `the conversations of plain Codexes go to the next agent once the person went back to each one`() async throws {
        let terminal = try await open()
        for (id, text) in [(first, said), (second, saidLater)] {
            try await startCodex(in: terminal, "codex", isLinked: false)
            try await codex("new \(id)", in: terminal)
            try await codex("say \(text)", in: terminal)
            // Long enough not to be only a command.
            try await Task.sleep(for: AgentTrail.shortest + .seconds(2))
            try await leaveCodex(terminal)
        }
        try await askAgainAsClaude(in: terminal)
        let refusal = CodexNotice.notRecognized(terminal, askedBy: .claudeCode, isChecked: true)
        try await need(await waitUntil(.seconds(20)) { await notices().contains(refusal) }, in: terminal)
        window.sendInput(terminal, "\u{03}")
        try #require(try await isInFront(nil, of: terminal))
        for id in [first, second] {
            try await startCodex(in: terminal, "nexo codex resume")
            try await codex("new \(id)", in: terminal)
            try await knows(id, in: terminal)
            try await leaveCodex(terminal)
        }
        try await askAgainAsClaude(in: terminal)
        let question = try await question(in: terminal)
        #expect(question.from == [.codex] && question.to == .claudeCode)
        #expect(try await window.client.answer(question, allow: true))
        #expect(await window.saw(terminal, "Feito."))
        // What was typed for the fake one is on the screen too.
        let counts = await [count(said, in: terminal), count(saidLater, in: terminal)]
        #expect(counts == [2, 2])
        window.sendInput(terminal, "\u{03}")
    }

    /// Two of them in the same `codex`, and the person goes back to the first.
    @Test func `the person hears of another conversation of the same plain Codex that stays`() async throws {
        let terminal = try await open()
        try await startCodex(in: terminal, "codex", isLinked: false)
        for (id, text) in [(first, said), (second, saidLater)] {
            try await codex("new \(id)", in: terminal)
            try await codex("say \(text)", in: terminal)
        }
        try await Task.sleep(for: AgentTrail.shortest + .seconds(2))
        try await leaveCodex(terminal)
        try await startCodex(in: terminal, "nexo codex resume")
        try await codex("new \(first)", in: terminal)
        try await knows(first, in: terminal)
        try await leaveCodex(terminal)
        try await askAgainAsClaude(in: terminal)
        let question = try await question(in: terminal)
        #expect(question.from == [.codex] && question.to == .claudeCode && question.mayMiss == [.codex])
        #expect(try await window.client.answer(question, allow: true))
        #expect(await window.saw(terminal, "Feito."))
        window.sendInput(terminal, "\u{03}")
    }

    /// The one that is linked later keeps its conversations in another folder, and can tell nothing of that one.
    @Test func `a plain Codex of another folder holds nothing, and the person hears that one may be missing`() async throws {
        let elsewhere = home + "/elsewhere", terminal = try await open()
        for folder in ["sessions", "tmp"] {
            try FileManager.default.createDirectory(atPath: elsewhere + "/" + folder, withIntermediateDirectories: true)
        }
        try await startCodex(in: terminal, "CODEX_HOME='\(elsewhere)' codex", isLinked: false)
        let run = try #require(ProcessRecord.read(Foreground.jobs(of: try await shell(of: terminal))?.first ?? 0)?.run)
        #expect(CodexFolder.read(of: run) == CodexHome.realFolder(elsewhere))
        try await codex("new \(first)", in: terminal)
        try await codex("say \(said)", in: terminal)
        try await Task.sleep(for: AgentTrail.shortest + .seconds(2))
        try await leaveCodex(terminal)
        try await startCodex(in: terminal)
        try await talk(saidLater, in: second, of: terminal)
        try await leaveCodex(terminal)
        try await askAgainAsClaude(in: terminal)
        let question = try await question(in: terminal)
        #expect(question.from == [.codex] && question.to == .claudeCode && question.mayMiss == [.codex])
        #expect(try await window.client.answer(question, allow: true))
        #expect(await window.saw(terminal, "Feito."))
        // What was typed for the fake one is on the screen too.
        let counts = await [count(said, in: terminal), count(saidLater, in: terminal)]
        #expect(counts == [1, 2])
        window.sendInput(terminal, "\u{03}")
    }

    /// Its conversation goes on in the terminal next to it, and that part is not of this one.
    @Test func `what was said after Codex left, in another terminal, does not go with its conversation`() async throws {
        let terminal = try await open(), neighbor = try await open()
        try await startCodex(in: terminal)
        try await talk(said, in: first, of: terminal)
        try await leaveCodex(terminal)
        // Codex only says the second.
        try await Task.sleep(for: .seconds(2))
        try await startCodex(in: neighbor, "nexo codex resume")
        try await talk(saidLater, in: first, of: neighbor)
        try await askAsClaude(in: terminal)
        let question = try await question(in: terminal)
        #expect(question.from == [.codex])
        #expect(try await window.client.answer(question, allow: true))
        #expect(await window.saw(terminal, "Feito."))
        let counts = await [count(said, in: terminal), count(saidLater, in: terminal)]
        #expect(counts == [2, 0])
        window.sendInput(terminal, "\u{03}")
        try await leaveCodex(neighbor)
    }

    /// As the window says when `codex` opens where another agent worked.
    @Test func `a plain Codex that was open for nothing does not hold the work of the one before it`() async throws {
        let terminal = try await open()
        try await runClaude(in: terminal, saying: said)
        try await startCodex(in: terminal, "codex", isLinked: false)
        try await Task.sleep(for: AgentTrail.shortest + .seconds(2))
        try await leaveCodex(terminal)
        try await startCodex(in: terminal)
        try await talk(saidLater, in: first, of: terminal)
        window.sendInput(terminal, "ask\n")
        let question = try await question(in: terminal)
        #expect(question.from == [.claudeCode] && question.to == .codex)
        #expect(try await window.client.answer(question, allow: true))
        try await gets(said, in: terminal)
        try await leaveCodex(terminal)
    }

    @Test func `the person hears once that a plain Codex could go on with the work`() async throws {
        let terminal = try await open()
        try await runClaude(in: terminal, saying: said)
        for _ in 0..<2 {
            try await startCodex(in: terminal, "codex", isLinked: false)
            #expect(await waitUntil { await notices() == [.canContinue(terminal, from: .claudeCode)] })
            try await Task.sleep(for: AgentTrail.settling + .seconds(1))
            try await leaveCodex(terminal)
        }
        #expect(await notices().count == 1)
    }

    // MARK: Wires

    /// The last question, as the window heard of it, once it is as `isRight` says.
    private func wireQuestion(
        in terminal: TerminalID, _ isRight: (AgentQuestion.State) -> Bool
    ) async throws -> AgentQuestion {
        var last: AgentQuestion?
        let isThere = await waitUntil(.seconds(30)) {
            last = await window.inbox.events.compactMap { if case .wireQuestion(let question) = $0 { question } else { nil } }.last
            return last.map { isRight($0.state) } == true
        }
        try await need(isThere, in: terminal)
        return try #require(last)
    }

    private func connect(_ first: WireEnd, _ second: WireEnd) async throws -> WireOutcome {
        try await window.client.connect(Wire(id: UUID(), first: first, second: second, firstAsks: true, secondAsks: false))
    }

    /// Two real helpers and two servers, each in its terminal. Only the question goes through, and only as a message in line.
    @Test func `a Codex asks another one and gets its answer, with nothing typed for them`() async throws {
        let project = UUID(), asker = try await open(project: project), other = try await open(project: project)
        try await startCodex(in: other)
        try await talk(said, in: second, of: other)
        // Only now: the service looks again and again at one where nothing was said, and `isKnown` has the last one it looked at.
        try await startCodex(in: asker)
        try await codex("new \(first)", in: asker)
        try await need(await waitUntil(.seconds(20)) { isKnown(first, hasStarted: false) }, in: asker)
        guard case .connected = try await connect(WireEnd(terminal: asker, agent: .codex), WireEnd(terminal: other, agent: .codex)) else {
            Issue.record("not connected")
            return
        }
        window.sendInput(asker, #"use ask_agent {"question":"Qual filtro?"}"# + "\n")
        let question = try await wireQuestion(in: other) { $0 == .delivered }
        #expect(question.from == asker && question.text == "Qual filtro?")
        // No setting of the conversation went along.
        #expect(lines.filter { $0.first == "queued" }.map { $0.dropFirst().joined(separator: " ") } == ["\(question.id.uuidString.lowercased()) []"])
        let kept = try String(contentsOfFile: "\(codexHome)/sessions/\(second).json", encoding: .utf8)
        #expect(kept.contains("Pergunta do Codex pelo Nexo") && kept.contains("Qual filtro?"))
        let typed = await window.text(other).contains("Qual filtro?")
        #expect(!typed)

        let answer = #"{"question_id":"\#(question.id.uuidString)","answer":"\#(saidLater)"}"#
        try await codex("use answer_agent \(answer)", in: other)
        try await need(await window.saw(asker, "=DONE= use"), in: asker)
        // First whose words they are, and then the words.
        let heard = await window.text(asker)
        #expect(heard.contains(saidLater) && heard.contains("=ANSWER= Resposta do Codex"))
        try await codex("rest", in: other)
        try await leaveCodex(asker)
        try await leaveCodex(other)
        #expect(await hasNothingLeft([]))
    }

    /// The real hook, started as Claude Code does: by a shell, in a session of its own. A Codex asks, and what comes out of the hook is
    /// what wakes the agent.
    @Test func `the hook of Claude Code waits, gives the question and leaves nothing behind`() async throws {
        let project = UUID(), asker = try await open(project: project), claude = try await open(project: project)
        try await startCodex(in: asker)
        try await codex("new \(first)", in: asker)
        let script = home + "/stop.sh", heard = home + "/heard", codes = home + "/codes"
        try Data("""
        echo '{"hook_event_name":"Stop"}' | NEXO_HOME='\(service.base.path)' '\(helper.path)' claude-hook 2> '\(heard)'
        echo $? >> '\(codes)'
        NEXO_HOME='\(service.base.path)' '\(helper.path)' claude-hook < /dev/null 2>> '\(heard)'
        echo $? >> '\(codes)'

        """.utf8).write(to: URL(filePath: script))
        window.sendInput(claude, "'\(agents.bin)/claude' --hook-apart '\(script)'\n")
        try #require(try await isInFront(.claudeCode, of: claude))
        let run = try await write(claude: UUID().uuidString.lowercased(), saying: said, in: claude, status: "idle")
        guard case .connected = try await connect(WireEnd(terminal: asker, agent: .codex), WireEnd(terminal: claude, agent: .claudeCode)) else {
            Issue.record("not connected")
            return
        }
        window.sendInput(asker, #"use ask_agent {"question":"Qual filtro?"}"# + "\n")
        // The second hook is the end of a turn without an answer.
        let question = try await wireQuestion(in: asker) { $0 == .unanswered(.turnEnded) }
        let text = try String(contentsOfFile: heard, encoding: .utf8)
        #expect(text.contains("Pergunta do Codex pelo Nexo") && text.contains("Qual filtro?") && text.contains(question.id.uuidString.lowercased()))
        #expect(try String(contentsOfFile: codes, encoding: .utf8) == "2\n")
        try await need(await window.saw(asker, "terminou o turno sem responder"), in: asker)
        kill(run.pid, SIGKILL)
        #expect(await waitUntil { (try? String(contentsOfFile: codes, encoding: .utf8)) == "2\n0\n" })
        try await leaveCodex(asker)
    }

    // MARK: Leaving

    @Test func `closing the terminal during a turn leaves nothing`() async throws {
        let terminal = try await open()
        try await startCodex(in: terminal)
        try await codex("turn", in: terminal)
        let server = try #require(log("server").first), keeper = parent(of: server)
        #expect(ProcessRecord.read(server)?.terminal == nil && ProcessRecord.read(keeper)?.terminal == nil)
        #expect(log("command").count == 1 && parent(of: keeper) == log("interface").first)
        _ = try await window.client.request(.close(terminal, evenIfRunning: true), as: CloseResult.self)
        #expect(await hasNothingLeft([keeper]))
    }

    @Test func `Codex that is killed leaves nothing`() async throws {
        let terminal = try await open()
        try await startCodex(in: terminal)
        try await codex("turn", in: terminal)
        let keeper = parent(of: try #require(log("server").first))
        kill(try #require(log("interface").last), SIGKILL)
        #expect(await hasNothingLeft([keeper]))
    }

    @Test func `a server that is killed gets another one, still linked`() async throws {
        let terminal = try await open()
        try await runClaude(in: terminal, saying: said)
        try await startCodex(in: terminal)
        let server = try #require(log("server").first), keeper = parent(of: server)
        kill(server, SIGKILL)
        try #require(await waitUntil { log("server").count == 2 })
        // The service still has to hear of the new one, and refuses until then.
        var asked = 0
        try #require(await waitUntil {
            if await window.inbox.events.contains(where: { if case .handoffAsked = $0 { true } else { false } }) { return true }
            if await count("=DONE= ask", in: terminal) == asked {
                window.sendInput(terminal, "ask\n")
                asked += 1
            }
            return false
        })
        let question = try await question(in: terminal)
        #expect(try await window.client.answer(question, allow: true))
        try await gets(said, in: terminal)
        // Also in the new one the screen came first.
        let other = try #require(log("server").last)
        #expect(hellos(to: other) == ["codex-tui"])
        try await talk(saidLater, in: second, of: terminal)
        #expect(hellos(to: other).first == "codex-tui" && hellos(to: other).contains("nexo"))
        try await leaveCodex(terminal)
        #expect(await hasNothingLeft([keeper]))
    }

    /// Codex only writes a conversation once something is said in it.
    @Test func `a server that is killed before anything was said takes an empty conversation with it, and holds nothing`() async throws {
        let terminal = try await open()
        try await runClaude(in: terminal, saying: said)
        try await startCodex(in: terminal)
        try await codex("new \(first)", in: terminal)
        try await need(await waitUntil(.seconds(20)) { isKnown(first, hasStarted: false) }, in: terminal)
        let server = try #require(log("server").first), known = service.base.appending(path: "service/codex-known")
        kill(server, SIGKILL)
        try await need(await waitUntil { log("server").count == 2 && ProcessRecord.read(server) == nil }, in: terminal)
        try FileManager.default.removeItem(atPath: "\(codexHome)/sessions/\(first).json")
        // The next look only has what was known before.
        try FileManager.default.removeItem(at: known)
        try await need(await waitUntil(.seconds(20)) { FileManager.default.fileExists(atPath: known.path) }, in: terminal)
        #expect(isKnown(first, hasStarted: false))
        try await leaveCodex(terminal)
        try await startCodex(in: terminal)
        window.sendInput(terminal, "ask\n")
        let question = try await question(in: terminal)
        #expect(question.from == [.claudeCode] && question.to == .codex)
        #expect(try await window.client.answer(question, allow: true))
        try await gets(said, in: terminal)
        try await leaveCodex(terminal)
        #expect(await notices().isEmpty)
    }

    /// As npm installs it: a launcher that starts the program and waits for it.
    @Test func `with only the launcher of the server killed, there is another one and nothing is left of the first`() async throws {
        let files = FileManager.default, real = home + "/real"
        try files.createDirectory(atPath: real, withIntermediateDirectories: true)
        try files.moveItem(atPath: bin + "/codex", toPath: real + "/codex")
        let script = """
            #!/bin/sh
            case "$*" in
            *--listen*) '\(real)/codex' "$@" & wait ;;
            *) exec '\(real)/codex' "$@" ;;
            esac

            """
        try script.write(toFile: bin + "/codex", atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/codex")
        let terminal = try await open()
        try await startCodex(in: terminal)
        let server = try #require(log("server").first), launcher = parent(of: server), keeper = parent(of: launcher)
        // The keeper looks every two seconds.
        try await Task.sleep(for: .seconds(3))
        kill(launcher, SIGKILL)
        let hasNext = await waitUntil(.seconds(20)) { log("server").count == 2 }
        try await need(hasNext, in: terminal)
        #expect(ProcessRecord.read(server) == nil)
        try await codex("new \(first)", in: terminal)
        try await codex("say \(said)", in: terminal)
        // The service may still have to hear of the new server, and only a title that comes after that counts.
        let hasHeard = try await waitUntil(.seconds(20)) {
            if isKnown(first) { return true }
            try await codex("title \(first)", in: terminal)
            try await Task.sleep(for: .milliseconds(200))
            return isKnown(first)
        }
        try await need(hasHeard, in: terminal)
        try await leaveCodex(terminal)
        #expect(await hasNothingLeft([keeper]))
    }

    /// The server is there, and nobody says yet whether it works.
    @Test func `with who watches over it killed before the link, Codex opens without the server, and the service ends it`() async throws {
        try set(["mute": "yes"])
        let terminal = try await open()
        window.sendInput(terminal, "nexo codex\n")
        // The one that is tried has a folder of its own, and tells nothing in the one of the person.
        try #require(await waitUntil {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: address.codexFolder.path)) ?? []
            return files.contains { $0.hasPrefix("trial-") }
        })
        let server = try #require(log("server").first), keeper = parent(of: server)
        kill(keeper, SIGKILL)
        try #require(await waitUntil { await count("=PLAIN=", in: terminal) == 1 }, "Codex did not open")
        #expect(await hasNothingLeft([keeper]))
        try await leaveCodex(terminal)
    }

    @Test func `with who watches over it killed, Codex goes on, and the service ends the server`() async throws {
        let terminal = try await open()
        try await startCodex(in: terminal)
        let server = try #require(log("server").first), keeper = parent(of: server)
        kill(keeper, SIGKILL)
        try await talk(said, in: first, of: terminal)
        #expect(ProcessRecord.read(server) != nil)
        try await leaveCodex(terminal)
        #expect(await hasNothingLeft([keeper]))
    }

    @Test func `with who watches over it killed, the service only leaves after the server`() async throws {
        let terminal = try await open()
        try await startCodex(in: terminal)
        try await codex("turn", in: terminal)
        let server = try #require(log("server").first), keeper = parent(of: server)
        kill(keeper, SIGKILL)
        try #require(await waitUntil { ProcessRecord.read(keeper) == nil })
        _ = try await window.client.request(.shutdownService, as: Done.self)
        try #require(await waitUntil { service.hasExited() })
        // Nobody is there anymore to end it later.
        #expect(ProcessRecord.read(server) == nil)
        #expect(await hasNothingLeft([keeper]))
    }
}

@Suite struct CommandLinkTests {
    @Test func `the command stays in the same place, and leads to the last app that was opened`() throws {
        let address = ServiceAddress(base: TestFolder.new("link")), files = FileManager.default
        try address.prepareFolder()
        defer { try? files.removeItem(at: address.base) }
        #expect(CommandLink.place(in: address, to: address.base.appending(path: "none")) == nil)
        let programs = ["/usr/bin/true", "/usr/bin/false"].map { URL(filePath: $0) }
        let places = programs.map { CommandLink.place(in: address, to: $0) }
        let place = try #require(places[0])
        #expect(places[1] == place && place == address.base.appending(path: "bin").path)
        #expect(try files.destinationOfSymbolicLink(atPath: place + "/nexo") == "/usr/bin/false")
        #expect(try files.contentsOfDirectory(atPath: place) == ["nexo"])
        #expect(try files.attributesOfItem(atPath: place)[.posixPermissions] as? Int == 0o700)

        let shell = UserShell(path: "/bin/zsh", environment: ["PATH": "/usr/bin:/bin"])
        #expect(shell.finding(commandsIn: place).environment["PATH"] == "/usr/bin:/bin:\(place)")
        #expect(shell.finding(commandsIn: nil).environment["PATH"] == "/usr/bin:/bin")
        // An empty part would look for programs in the folder where the person is.
        for environment in [[:], ["PATH": ""]] {
            #expect(UserShell(path: "/bin/zsh", environment: environment).finding(commandsIn: place).environment["PATH"] == place)
        }
    }

    @Test func `a folder that someone else put there, or that would break the PATH, is not used`() throws {
        let address = ServiceAddress(base: TestFolder.new("link")), files = FileManager.default
        try address.prepareFolder()
        defer { try? files.removeItem(at: address.base) }
        try files.createSymbolicLink(atPath: address.base.appending(path: "bin").path, withDestinationPath: "/tmp")
        #expect(CommandLink.place(in: address, to: URL(filePath: "/usr/bin/true")) == nil)
        let odd = ServiceAddress(base: TestFolder.new("a:b"))
        try odd.prepareFolder()
        defer { try? files.removeItem(at: odd.base) }
        #expect(CommandLink.place(in: odd, to: URL(filePath: "/usr/bin/true")) == nil)
    }
}
