import Foundation
@testable import NexoProcess
import NexoProtocol
import Testing

/// A system with only the processes that the test says.
private final class Processes {
    static let service: pid_t = 100
    var records: [pid_t: ProcessRecord] = [:]
    var agents: [pid_t: Agent] = [:]
    /// Of the readings, to change something between two of them.
    var reads = 0
    var beforeRead: (Int) -> Void = { _ in }

    func add(_ pid: pid_t, parent: pid_t, terminal: Int32? = 7, _ agent: Agent? = nil, since start: Int64 = 1) {
        records[pid] = ProcessRecord(run: ProcessRun(pid: pid, seconds: start, microseconds: 0), parent: parent, terminal: terminal)
        agents[pid] = agent
    }

    func find(_ caller: pid_t, among shells: [AgentCaller.Shell], isHook: Bool = false) -> Result<AgentCaller, AgentCaller.Refusal> {
        do throws(AgentCaller.Refusal) {
            return .success(try AgentCaller.find(caller, among: shells, of: Self.service, isHook: isHook, read: { pid in
                reads += 1
                beforeRead(reads)
                return records[pid]
            }, agent: { agents[$0] }))
        } catch {
            return .failure(error)
        }
    }
}

@Suite struct AgentCallerTests {
    private let processes = Processes()
    private let one = AgentCaller.Shell(terminal: TerminalID(), pid: 200), other = AgentCaller.Shell(terminal: TerminalID(), pid: 300)

    init() {
        // The service, two shells, and the helper of a Codex in the first one.
        processes.add(100, parent: 1, terminal: nil)
        processes.add(200, parent: 100)
        processes.add(300, parent: 100, terminal: 8)
        processes.add(210, parent: 200, .codex)
        processes.add(220, parent: 210)
    }

    private func find(_ caller: pid_t = 220) -> Result<AgentCaller, AgentCaller.Refusal> { processes.find(caller, among: [one, other]) }

    @Test func `the terminal is the one of the shell above, and the agent the one between them`() throws {
        let found = try find().get()
        #expect(found.terminal == one.terminal && found.shell.pid == 200 && found.agent == .codex && found.run.pid == 210)
        #expect(found.chain.map(\.pid) == [220, 210, 200])
        // An installed Codex is a script that starts the program.
        processes.add(215, parent: 210, .codex)
        processes.add(220, parent: 215)
        #expect(try find().get().run.pid == 210)
        // `exec codex`, in the place of the shell.
        processes.add(200, parent: 100, .codex)
        processes.add(220, parent: 200)
        #expect(try find().get().run.pid == 200)
    }

    @Test func `it has to descend from the shell and also have its terminal`() {
        // Descends, with another terminal or none, as after `setsid`.
        for terminal in [nil, 8] as [Int32?] {
            processes.add(220, parent: 210, terminal: terminal)
            #expect(find() == .failure(.otherTerminal))
        }
        // Has the terminal, and lost its parent.
        processes.add(220, parent: 1)
        #expect(find() == .failure(.outside))
        // The agent opened a session of its own.
        processes.add(220, parent: 210)
        processes.add(210, parent: 200, terminal: nil, .codex)
        #expect(find() == .failure(.otherTerminal))
        // The shell has none anymore.
        processes.add(200, parent: 100, terminal: nil)
        processes.add(220, parent: 200, terminal: nil)
        #expect(find() == .failure(.otherTerminal))
    }

    /// Claude Code starts each hook in a session of its own.
    @Test func `a hook may have no terminal, and everything else counts for it too`() throws {
        func hook(_ caller: pid_t = 220) -> Result<AgentCaller, AgentCaller.Refusal> {
            processes.find(caller, among: [one, other], isHook: true)
        }
        processes.add(210, parent: 200, .claudeCode)
        // The shell that runs its line, and the helper.
        processes.add(220, parent: 210, terminal: nil)
        processes.add(221, parent: 220, terminal: nil)
        for caller in [220, 221] as [pid_t] {
            #expect(try hook(caller).get().run.pid == 210 && find(caller) == .failure(.otherTerminal))
        }
        // Left running by an agent that is gone.
        processes.add(221, parent: 1, terminal: nil)
        #expect(hook(221) == .failure(.outside))
        // Another terminal is not none, and with an agent in between it is of that one.
        processes.add(220, parent: 210, terminal: 8)
        #expect(hook() == .failure(.otherTerminal))
        processes.add(215, parent: 210, terminal: nil, .codex)
        processes.add(220, parent: 215, terminal: nil)
        #expect(hook() == .failure(.severalAgents))
        // The agent itself has to be in the terminal.
        processes.add(210, parent: 200, terminal: nil, .claudeCode)
        processes.add(220, parent: 210, terminal: nil)
        #expect(hook() == .failure(.otherTerminal))
    }

    @Test func `outside the terminals there is no answer`() {
        processes.add(500, parent: 1, terminal: 9, .codex)
        processes.add(510, parent: 500, terminal: 9)
        #expect(find(510) == .failure(.outside))
        #expect(processes.find(220, among: []) == .failure(.outside))
        #expect(find(999) == .failure(.exited))
        // The number of a shell that is not of this service anymore.
        processes.add(200, parent: 1)
        #expect(find() == .failure(.outside))
        // A circle ends.
        processes.add(600, parent: 601)
        processes.add(601, parent: 600)
        #expect(find(600) == .failure(.outside))
    }

    @Test func `only an agent asks, and only one kind of them`() {
        processes.add(230, parent: 200)
        #expect(find(230) == .failure(.noAgent))
        // What asks is no agent for having the name of one.
        processes.add(230, parent: 200, .codex)
        #expect(find(230) == .failure(.noAgent))
        processes.add(240, parent: 210, .claudeCode)
        processes.add(250, parent: 240)
        #expect(find(250) == .failure(.severalAgents))
        // Nexo shows OpenCode, and what it does or calls is of nobody that takes part.
        processes.add(260, parent: 200, .openCode)
        processes.add(270, parent: 260)
        #expect(find(270) == .failure(.noAgent))
        processes.add(280, parent: 260, .claudeCode)
        processes.add(290, parent: 280)
        #expect(find(290) == .failure(.severalAgents))
    }

    /// What an agent says of itself only counts from the one the terminal shows.
    @Test func `an agent inside another of the same kind is told apart, and the shell of a hook is not one`() throws {
        processes.add(210, parent: 200, .antigravity)
        processes.add(215, parent: 210)
        processes.add(220, parent: 215)
        let hook = try find().get()
        #expect(hook.agent == .antigravity && hook.run.pid == 210 && hook.isDirect)
        processes.add(215, parent: 210, .antigravity)
        let nested = try find().get()
        #expect(nested.run.pid == 210 && !nested.isDirect)
    }

    @Test func `someone who leaves on the way is a refusal`() {
        for pid in [210, 200] as [pid_t] {
            let before = processes.records
            processes.records[pid] = nil
            #expect(find() == .failure(.exited))
            processes.records = before
        }
    }

    @Test func `a number that goes to another process during the look is a refusal`() {
        // Three readings on the way up, and then one more of each.
        for (at, pid) in [(4, 220), (5, 210), (6, 200)] as [(Int, pid_t)] {
            let before = processes.records
            processes.reads = 0
            processes.beforeRead = { [processes] in
                guard $0 == at, let record = processes.records[pid] else { return }
                processes.add(pid, parent: record.parent, terminal: record.terminal, processes.agents[pid], since: 2)
            }
            #expect(find() == .failure(.changed))
            // Or lost its parent, or left.
            processes.records = before
            processes.reads = 0
            processes.beforeRead = { [processes] in if $0 == at { processes.records[pid] = nil } }
            #expect(find() == .failure(.changed))
            processes.records = before
        }
    }

    // MARK: The real ones

    @Test func `the system tells when this process began, and who started it`() throws {
        let me = try #require(ProcessRecord.read(getpid())), again = ProcessRecord.read(getpid())
        #expect(me == again && me.run.pid == getpid() && me.parent == getppid() && me.run.isAlive)
        #expect(!ProcessRun(pid: getpid(), seconds: me.run.seconds - 1, microseconds: 0).isAlive)
        #expect(ProcessRecord.read(0) == nil && ProcessRecord.read(-1) == nil)
        #expect(ProcessRecord.folder(of: getpid()) != nil)
        // Nobody opened a terminal here.
        #expect(throws: AgentCaller.Refusal.outside) { try AgentCaller.find(getpid(), among: []) }
    }
}
