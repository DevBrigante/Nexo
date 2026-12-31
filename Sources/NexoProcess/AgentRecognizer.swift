import CNexoPosix
import Foundation
import NexoProtocol

/// A process of the foreground group, as the system lists it.
struct SeenProcess: Equatable, Sendable {
    let pid: pid_t
    let parent: pid_t
    /// The one the system keeps, which behind a link may be the name of the file: `2.1.356`.
    let systemName: String?

    /// Those of the group that are still running, up to 256.
    static func members(of group: pid_t) -> [SeenProcess] {
        guard group > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: 256)
        let count = nexo_group_members(group, &pids, Int32(pids.count))
        return pids.prefix(Int(max(count, 0))).compactMap { pid in
            let parent = nexo_parent(pid)
            // Already gone, or only waiting for its parent to notice.
            guard parent >= 0 else { return nil }
            return SeenProcess(pid: pid, parent: parent, systemName: ProgramName.systemName(pid))
        }
    }
}

/// Which agent is in the foreground, by the names of its processes alone: never by the screen, the title or an argument.
enum AgentRecognizer {
    private static let names: [String: Agent] = [
        "claude": .claudeCode, "codex": .codex, "agy": .antigravity, "opencode": .openCode,
    ]

    /// The shallowest one in the tree wins, so a `codex` that Claude Code calls does not take its place. `invokedName` is
    /// asked only when the system name says nothing.
    static func recognize(_ group: [SeenProcess], invokedName: (pid_t) -> String?) -> Agent? {
        find(in: group, invokedName: invokedName)?.agent
    }

    /// The same, with the process it is.
    static func find(in group: [SeenProcess], invokedName: (pid_t) -> String?) -> (agent: Agent, pid: pid_t)? {
        let parents = Dictionary(group.map { ($0.pid, $0.parent) }) { first, _ in first }
        func depth(_ process: SeenProcess) -> Int {
            var depth = 0, next = process.parent
            // A number the system reused while the list was being read could close a circle.
            while let parent = parents[next], depth < group.count {
                depth += 1
                next = parent
            }
            return depth
        }
        let ordered = group.map { (depth: depth($0), process: $0) }
            .sorted { ($0.depth, $0.process.pid) < ($1.depth, $1.process.pid) }
        for (_, process) in ordered {
            if let agent = process.systemName.flatMap({ names[$0] }) ?? invokedName(process.pid).flatMap({ names[$0] }) {
                return (agent, process.pid)
            }
        }
        return nil
    }

    /// Of one process, whatever is around it.
    static func agent(in pid: pid_t) -> Agent? {
        ProgramName.systemName(pid).flatMap { names[$0] } ?? ProgramName.invokedName(pid).flatMap { names[$0] }
    }
}

/// What is in the foreground of the terminal.
public enum Foreground: Equatable, Sendable {
    case shell
    /// The name is missing when the system does not report it.
    case program(name: String?, agent: Agent?)

    /// There is something, or it was not possible to tell. Never taken for a free shell, which closes without a question.
    public static let unknown = Foreground.program(name: nil, agent: nil)

    /// `shell` is the process the terminal opened, as `name`, and `group` asks which one the terminal has in front.
    public static func read(shell: pid_t, openedAs name: String, group: () -> pid_t) -> Foreground {
        look(shell: shell, openedAs: name, group: group).foreground
    }

    /// The same, and which process the agent is.
    public static func look(
        shell: pid_t, openedAs name: String, group: () -> pid_t
    ) -> (foreground: Foreground, agent: SeenAgent?) {
        for attempt in 0..<3 {
            // The program may have just exited, and the shell takes the terminal back in a moment.
            if attempt > 0 { usleep(1000) }
            let group = group()
            if group == shell {
                let found = ProgramName.occupant(of: shell, openedAs: name)
                // Only with `exec` is there an agent in the place of the shell, and it may still be a process that this one started.
                return (found, found.agent == nil ? nil : SeenAgent(among: SeenProcess.members(of: shell)))
            }
            let members = SeenProcess.members(of: group)
            let found = decide(group: group, shell: shell, members: members)
            if found != .unknown { return (found, found.agent == nil ? nil : SeenAgent(among: members)) }
        }
        // A shell on its way out runs nothing anymore.
        return (ProgramName.hasExited(shell) ? .shell : .unknown, nil)
    }

    private var agent: Agent? { if case .program(_, let agent) = self { agent } else { nil } }

    /// The process groups of the jobs of the shell, also the one in front. `nil` when the system does not tell.
    public static func jobs(of shell: pid_t) -> Set<pid_t>? {
        var groups = [pid_t](repeating: 0, count: 1024)
        let count = nexo_shell_jobs(shell, &groups, Int32(groups.count))
        return count < 0 ? nil : Set(groups.prefix(Int(count)))
    }

    /// With the shell in front, what it still has in the background or suspended: the job of the lowest number that has a
    /// name, or `.shell` without any. `waiting` sleeps between the attempts, which the service cannot do: it would hold
    /// every terminal.
    public static func background(of shell: pid_t, waiting: Bool = false) -> Foreground {
        // One without a name may have just exited, and then is not in the next list. If it still is, it is a program the
        // system does not name, such as `sudo`.
        for attempt in 0..<(waiting ? 3 : 2) {
            if waiting, attempt > 0 { usleep(1000) }
            guard let groups = jobs(of: shell) else { continue }
            if groups.isEmpty { return .shell }
            for group in groups.sorted() {
                let found = decide(
                    group: group, shell: shell, members: SeenProcess.members(of: group),
                    programName: { ProgramName.read($0, waiting: waiting) }
                )
                if found != .unknown { return found }
            }
        }
        return ProgramName.hasExited(shell) ? .shell : .unknown
    }

    /// `group` is what the terminal reports, zero or less when it reports nothing.
    static func decide(
        group: pid_t, shell: pid_t, members: [SeenProcess],
        invokedName: (pid_t) -> String? = ProgramName.invokedName, programName: (pid_t) -> String? = ProgramName.read
    ) -> Foreground {
        if group > 0, group == shell { return .shell }
        guard group > 0, let leader = members.first(where: { $0.pid == group }) ?? members.first else { return .unknown }
        if let agent = AgentRecognizer.recognize(members, invokedName: invokedName) {
            return .program(name: agent.displayName, agent: agent)
        }
        return .program(name: programName(leader.pid), agent: nil)
    }
}
