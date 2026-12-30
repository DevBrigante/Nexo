import Foundation
@testable import NexoProcess
import NexoProtocol
import Testing

/// A system with only the processes that the test says.
private final class Processes {
    static let service: pid_t = 100
    var records: [pid_t: ProcessRecord] = [:]
    var agents: [pid_t: Agent] = [:]
    var fronts: [pid_t: pid_t] = [:]
    /// Of the one with the same number as the group.
    var seen: SeenAgent?

    func add(_ pid: pid_t, parent: pid_t, terminal: Int32? = 7, _ agent: Agent? = nil, since start: Int64 = 1) {
        records[pid] = ProcessRecord(run: ProcessRun(pid: pid, seconds: start, microseconds: 0), parent: parent, terminal: terminal)
        agents[pid] = agent
    }

    func run(_ pid: pid_t) -> ProcessRun { records[pid]!.run }
}

@Suite struct LinkedCodexTests {
    private let processes = Processes()
    private let one = AgentCaller.Shell(terminal: TerminalID(), pid: 200), other = AgentCaller.Shell(terminal: TerminalID(), pid: 300)
    private let linked: LinkedCodex

    /// Codex in the first terminal, with its keeper, its server and the helper that the server started.
    init() {
        processes.add(100, parent: 1, terminal: nil)
        processes.add(200, parent: 100)
        processes.add(300, parent: 100, terminal: 8)
        processes.add(210, parent: 200, .codex)
        processes.add(211, parent: 210, terminal: nil)
        processes.add(212, parent: 211, terminal: nil, .codex)
        processes.add(213, parent: 212, terminal: nil)
        processes.fronts[210] = 210
        processes.seen = SeenAgent(agent: .codex, run: processes.run(210))
        linked = LinkedCodex(terminal: one.terminal, interface: processes.run(210), server: processes.run(212))
    }

    private func find(_ caller: pid_t = 213, _ all: [LinkedCodex]? = nil) -> Result<AgentCaller, AgentCaller.Refusal> {
        do throws(AgentCaller.Refusal) {
            return .success(try AgentCaller.find(
                caller, among: [one, other], linked: all ?? [linked], of: Processes.service, read: { processes.records[$0] },
                agent: { processes.agents[$0] },
                front: FrontReading(groups: { (210, processes.fronts[$0] ?? 0) }, agent: { _ in processes.seen })
            ))
        } catch {
            return .failure(error)
        }
    }

    @Test func `what the server of a linked Codex starts asks for the terminal of that Codex`() throws {
        let found = try find().get()
        #expect(found.terminal == one.terminal && found.shell.pid == 200 && found.agent == .codex && found.run.pid == 210)
        #expect(found.chain.map(\.pid) == [213, 212, 210, 200])
        // Installed by npm: what the person opened starts the program.
        processes.add(215, parent: 210, .codex)
        processes.seen = SeenAgent(agent: .codex, run: processes.run(215))
        #expect(try find().get().run.pid == 215)
        #expect(try find().get().chain.contains(processes.run(215)))
        // By mise, with more in between, and never another agent.
        processes.add(217, parent: 215, .codex)
        processes.agents[215] = nil
        processes.seen = SeenAgent(agent: .codex, run: processes.run(217))
        #expect(try find().get().run.pid == 217)
        #expect(try find().get().chain.map(\.pid) == [213, 212, 210, 200, 217, 215])
        processes.agents[215] = .claudeCode
        #expect(find() == .failure(.noAgent))
    }

    @Test func `without a link, or with a terminal, the rule is the same as always`() {
        #expect(find(213, []) == .failure(.otherTerminal))
        processes.add(500, parent: 1, terminal: nil)
        #expect(find(500) == .failure(.outside))
        #expect(find(999) == .failure(.exited))
        // From the first terminal, without the server.
        processes.add(220, parent: 210)
        #expect((try? find(220).get())?.run.pid == 210)
        processes.add(320, parent: 300, terminal: 8)
        #expect(find(320) == .failure(.noAgent))
    }

    @Test func `a server or an interface with the number of an earlier one is not it`() {
        processes.add(212, parent: 211, terminal: nil, .codex, since: 2)
        #expect(find() == .failure(.otherTerminal) || find() == .failure(.outside))
        processes.add(212, parent: 211, terminal: nil, .codex)
        processes.add(210, parent: 200, .codex, since: 2)
        #expect(find() == .failure(.outside))
    }

    @Test func `the interface has to be in front, and in the terminal of the link`() {
        processes.fronts[210] = 200
        #expect(find() == .failure(.noAgent))
        processes.fronts[210] = 210
        processes.seen = nil
        #expect(find() == .failure(.noAgent))
        processes.seen = SeenAgent(agent: .claudeCode, run: processes.run(210))
        #expect(find() == .failure(.noAgent))
        // Another Codex, in front of this one.
        processes.add(230, parent: 200, .codex)
        processes.seen = SeenAgent(agent: .codex, run: processes.run(230))
        #expect(find() == .failure(.noAgent))
        processes.seen = SeenAgent(agent: .codex, run: processes.run(210))
        #expect(find(213, [LinkedCodex(terminal: other.terminal, interface: linked.interface, server: linked.server)]) == .failure(.outside))
        processes.add(210, parent: 200, terminal: 9, .codex)
        #expect(find() == .failure(.otherTerminal))
        processes.add(210, parent: 1, .codex)
        #expect(find() == .failure(.outside))
    }

    /// Codex may run another agent, and that one is not who the person sees.
    @Test func `another agent below the server gets nothing`() {
        processes.add(214, parent: 212, terminal: nil, .claudeCode)
        processes.add(216, parent: 214, terminal: nil)
        #expect(find(216) == .failure(.severalAgents))
    }

    @Test func `the place of a process is the terminal it has and descends from`() throws {
        func place(_ pid: pid_t) -> Result<AgentCaller.Place, AgentCaller.Refusal> {
            do throws(AgentCaller.Refusal) {
                return .success(try AgentCaller.place(of: pid, among: [one, other], of: Processes.service) { processes.records[$0] })
            } catch {
                return .failure(error)
            }
        }
        let found = try place(210).get()
        #expect(found.terminal == one.terminal && found.shell.pid == 200 && found.run.pid == 210)
        #expect(place(211) == .failure(.otherTerminal) && place(500) == .failure(.exited))
        processes.add(500, parent: 1)
        #expect(place(500) == .failure(.outside))
        processes.add(510, parent: 300)
        #expect(place(510) == .failure(.otherTerminal))
    }
}
