import CNexoPosix
import Foundation
import NexoProtocol

/// A Codex that `nexo codex` opened, whose work is done by a server that has no terminal.
public struct LinkedCodex: Equatable, Sendable {
    public let terminal: TerminalID
    /// The one in the terminal, which the person sees.
    public let interface: ProcessRun
    public let server: ProcessRun

    public init(terminal: TerminalID, interface: ProcessRun, server: ProcessRun) {
        self.terminal = terminal
        self.interface = interface
        self.server = server
    }
}

/// What the system tells of who has a terminal in front.
struct FrontReading {
    /// The group of the process, and the one in front of its terminal.
    var groups: (pid_t) -> (own: pid_t, front: pid_t)
    /// The agent of a group.
    var agent: (pid_t) -> SeenAgent?

    static var system: FrontReading {
        FrontReading(
            groups: { (getpgid($0), nexo_foreground_group_of($0)) },
            agent: { SeenAgent(among: SeenProcess.members(of: $0)) }
        )
    }
}

extension ProcessRun {
    /// Whether it is in the group that its terminal has in front.
    public var isInFront: Bool {
        let groups = FrontReading.system.groups(pid)
        return isAlive && groups.own > 0 && groups.own == groups.front
    }
}

extension AgentCaller {
    /// Where a process is, without any agent in it yet.
    public struct Place: Equatable, Sendable {
        public let terminal: TerminalID
        public let shell: ProcessRun
        public let run: ProcessRun
    }

    /// The terminal that a process is in: it descends from its shell and has it as its controlling terminal, as an agent has to.
    public static func place(of caller: pid_t, among shells: [Shell]) throws(Refusal) -> Place {
        try place(of: caller, among: shells, of: getpid(), read: ProcessRecord.read)
    }

    static func place(
        of caller: pid_t, among shells: [Shell], of service: pid_t, read: (pid_t) -> ProcessRecord?
    ) throws(Refusal) -> Place {
        let (terminal, records) = try climb(from: caller, among: shells, of: service, read: read)
        guard let asking = records.first, let shell = records.last, let device = shell.terminal, asking.terminal == device else {
            throw .otherTerminal
        }
        guard records.allSatisfy({ read($0.run.pid) == $0 }) else { throw .changed }
        return Place(terminal: terminal, shell: shell.run, run: asking.run)
    }

    /// The same as `find`, and also for what a linked Codex starts, which has no terminal. That one has to descend from the
    /// server, the same as when it was linked, and the interface has to be in front in its terminal.
    public static func find(_ caller: pid_t, among shells: [Shell], linked: [LinkedCodex]) throws(Refusal) -> AgentCaller {
        try find(
            caller, among: shells, linked: linked, of: getpid(), read: ProcessRecord.read, agent: AgentRecognizer.agent, front: .system
        )
    }

    static func find(
        _ caller: pid_t, among shells: [Shell], linked: [LinkedCodex], of service: pid_t, read: (pid_t) -> ProcessRecord?,
        agent: (pid_t) -> Agent?, front: FrontReading
    ) throws(Refusal) -> AgentCaller {
        guard let asking = read(caller) else { throw .exited }
        // With a terminal, nothing here is for it.
        guard asking.terminal == nil, !linked.isEmpty else {
            return try find(caller, among: shells, of: service, read: read, agent: agent)
        }
        let servers = Dictionary(linked.map { ($0.server, $0) }) { first, _ in first }
        var records = [asking]
        while let last = records.last, servers[last.run] == nil {
            guard last.parent > 1, records.count < maxDepth else { throw .outside }
            guard let next = read(last.parent) else { throw .exited }
            records.append(next)
        }
        guard let server = records.last, let codex = servers[server.run] else { throw .outside }
        // Another agent that Codex called is not who the person sees. The server is Codex by what it answered, whatever its name.
        guard records.dropFirst().dropLast().allSatisfy({ (agent($0.run.pid) ?? .codex) == .codex }) else { throw .severalAgents }
        guard records.allSatisfy({ $0.terminal == nil }) else { throw .otherTerminal }

        let (terminal, above) = try climb(from: codex.interface.pid, among: shells, of: service, read: read)
        guard above.first?.run == codex.interface, terminal == codex.terminal, let shell = above.last else { throw .outside }
        guard let device = shell.terminal, above.first?.terminal == device else { throw .otherTerminal }
        guard above.allSatisfy({ (agent($0.run.pid) ?? .codex) == .codex }) else { throw .severalAgents }

        let groups = front.groups(codex.interface.pid)
        guard groups.own > 0, groups.own == groups.front, let seen = front.agent(groups.own), seen.agent == .codex
        else { throw .noAgent }
        // Installed by npm or mise, the one with the name is started by the one that was opened, or by others in between.
        var below: [ProcessRecord] = [], next = seen.run.pid
        while next != codex.interface.pid {
            guard next > 1, below.count < maxDepth, let record = read(next), (agent(next) ?? .codex) == .codex else { throw .noAgent }
            below.append(record)
            next = record.parent
        }
        guard seen.run == below.first?.run ?? codex.interface else { throw .noAgent }

        for record in records + above + below {
            guard read(record.run.pid) == record else { throw .changed }
        }
        let chain = (records + above + below).map(\.run)
        return AgentCaller(terminal: terminal, shell: shell.run, agent: .codex, run: seen.run, chain: chain)
    }
}
