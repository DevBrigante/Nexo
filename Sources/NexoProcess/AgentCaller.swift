import Foundation
import NexoProtocol

/// Which terminal a request came from, by what the system tells of the process that made it: never by an environment variable,
/// an argument or anything it says of itself.
///
/// It has to descend from the shell of the terminal and also have it as its controlling terminal. Alone, the first lets in what
/// opened a session of its own, and the second an orphan that was left behind.
public struct AgentCaller: Equatable, Sendable {
    public struct Shell: Equatable, Sendable {
        public let terminal: TerminalID
        public let pid: pid_t

        public init(terminal: TerminalID, pid: pid_t) {
            self.terminal = terminal
            self.pid = pid
        }
    }

    public enum Refusal: Error, Equatable, Sendable {
        /// Someone on the way to the shell is gone.
        case exited
        /// It does not descend from any of the shells.
        case outside
        /// It descends from a shell, and has another terminal or none.
        case otherTerminal
        case noAgent
        /// One agent called another one. The text would go to a company that the person does not see in the terminal.
        case severalAgents
        /// What was read does not hold anymore, and may be of two processes with the same number.
        case changed
    }

    public let terminal: TerminalID
    public let shell: ProcessRun
    public let agent: Agent
    /// Of the agent. With more than one of the same agent on the way, the closest to the shell.
    public let run: ProcessRun
    /// From who asked up to the shell.
    public let chain: [ProcessRun]
    /// No other agent is between who asked and this one, not even of the same kind.
    public let isDirect: Bool

    /// Nobody goes further up than this.
    public static let maxDepth = 64

    public init(terminal: TerminalID, shell: ProcessRun, agent: Agent, run: ProcessRun, chain: [ProcessRun], isDirect: Bool = true) {
        self.terminal = terminal
        self.shell = shell
        self.agent = agent
        self.run = run
        self.chain = chain
        self.isDirect = isDirect
    }

    /// `shells` are of this very process, which started them and has not let go of their numbers.
    public static func find(_ caller: pid_t, among shells: [Shell]) throws(Refusal) -> AgentCaller {
        try find(caller, among: shells, of: getpid(), read: ProcessRecord.read, agent: AgentRecognizer.agent)
    }

    /// The same for a hook, which Claude Code starts in a session of its own, without a terminal. The agent still has the one of the
    /// shell, and what lost its parent, as anything that was left running does, is still nobody.
    public static func findHook(_ caller: pid_t, among shells: [Shell]) throws(Refusal) -> AgentCaller {
        try find(caller, among: shells, of: getpid(), isHook: true, read: ProcessRecord.read, agent: AgentRecognizer.agent)
    }

    static func find(
        _ caller: pid_t, among shells: [Shell], of service: pid_t, isHook: Bool = false, read: (pid_t) -> ProcessRecord?,
        agent: (pid_t) -> Agent?
    ) throws(Refusal) -> AgentCaller {
        let (terminal, records) = try climb(from: caller, among: shells, of: service, read: read)
        guard let asking = records.first, let shell = records.last else { throw .exited }
        guard let device = shell.terminal, asking.terminal == device || isHook && asking.terminal == nil else { throw .otherTerminal }

        // Not who asked, which is no agent whatever its name is. The shell too: `exec` may have put the agent in its place.
        let agents = records.dropFirst().compactMap { record in agent(record.run.pid).map { (agent: $0, record: record) } }
        guard let found = agents.last else { throw .noAgent }
        guard agents.allSatisfy({ $0.agent == found.agent }) else { throw .severalAgents }
        guard found.agent.connects else { throw .noAgent }
        guard agents.allSatisfy({ $0.record.terminal == device }) else { throw .otherTerminal }

        // A number may have gone to another process between two readings. Then the one below it lost its parent, and this shows
        // it: whoever still has the same parent had it all along.
        for record in records {
            guard read(record.run.pid) == record else { throw .changed }
        }
        return AgentCaller(
            terminal: terminal, shell: shell.run, agent: found.agent, run: found.record.run, chain: records.map(\.run),
            isDirect: agents.count == 1
        )
    }

    /// From this process up to one of the shells, which `service` started.
    static func climb(
        from caller: pid_t, among shells: [Shell], of service: pid_t, read: (pid_t) -> ProcessRecord?
    ) throws(Refusal) -> (terminal: TerminalID, records: [ProcessRecord]) {
        let terminals = Dictionary(shells.map { ($0.pid, $0.terminal) }) { first, _ in first }
        guard var last = read(caller) else { throw .exited }
        var records = [last]
        while terminals[last.run.pid] == nil {
            guard last.parent > 1, records.count < maxDepth else { throw .outside }
            guard let next = read(last.parent) else { throw .exited }
            records.append(next)
            last = next
        }
        guard let terminal = terminals[last.run.pid], last.parent == service else { throw .outside }
        return (terminal, records)
    }
}
