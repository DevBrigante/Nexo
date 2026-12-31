import CNexoPosix
import Foundation

/// Ends a program that has no terminal and everything it started, and leaves nothing of it behind.
///
/// Codex waits for the turn to end at the first SIGTERM, and leaves at once with the second. SIGKILL alone would leave behind
/// what it was running.
public struct ProcessEnding: Sendable {
    public var second = Duration.milliseconds(500)
    public var kill = Duration.seconds(3)
    public var last = Duration.seconds(1)

    public init() {}

    /// Blocks its thread until it is gone. `reap` is for who started it, and takes it away as soon as it has exited. `others` are the
    /// ones that it had started when it was last seen: once it is gone, the system does not tell.
    public func end(_ run: ProcessRun, and others: Set<ProcessRun> = [], reap: () -> Void = {}) {
        var all = others.union(Self.descendants(of: run))
        for (number, limit) in [(SIGTERM, second), (SIGTERM, kill), (SIGKILL, last)] {
            all.formUnion(Self.descendants(of: run))
            guard Self.signal(run, number) else { break }
            if Self.wait(limit, until: {
                reap()
                return !run.isAlive
            }) { break }
        }
        for (number, limit) in [(SIGTERM, second), (SIGKILL, last)] {
            all = all.filter(\.isAlive)
            guard !all.isEmpty else { return }
            // One that starts another right before it leaves.
            for one in all { all.formUnion(Self.descendants(of: one)) }
            for one in all { _ = Self.signal(one, number) }
            if Self.wait(limit, until: { !all.contains(where: \.isAlive) }) { return }
        }
    }

    /// The group leader is our unreaped child, so its group number cannot be reused during cleanup.
    static func endChatGroup(_ leader: pid_t, tracking tracked: ChatDescendants) -> Bool {
        var tracked = tracked
        let ending = ProcessEnding()
        for (signal, limit) in [(SIGTERM, ending.second), (SIGTERM, ending.kill), (SIGKILL, ending.last)] {
            tracked.refresh()
            tracked.findSessionMembers()
            _ = Darwin.kill(-leader, signal)
            for child in tracked.runs where getpgid(child.pid) != leader { _ = Self.signal(child, signal) }
            if wait(limit, until: {
                tracked.findSessionMembers()
                return nexo_chat_group_live(leader) == 0 && !tracked.runs.contains(where: \.isAlive)
            }), !tracked.uncertain { return true }
        }
        return false
    }

    /// False when it was already gone.
    private static func signal(_ run: ProcessRun, _ number: Int32) -> Bool { run.isAlive && Darwin.kill(run.pid, number) == 0 }

    private static func wait(_ limit: Duration, until isDone: () -> Bool) -> Bool {
        let end = SuspendingClock.now + limit
        while !isDone() {
            guard SuspendingClock.now < end else { return false }
            usleep(20_000)
        }
        return true
    }

    /// The live ones, without it. What the system does not tell is left out.
    public static func descendants(of run: ProcessRun) -> Set<ProcessRun> {
        guard run.isAlive else { return [] }
        var found: Set<ProcessRun> = [], next = [run.pid], children = [pid_t](repeating: 0, count: 1024)
        while let pid = next.popLast() {
            let count = nexo_children(pid, &children, Int32(children.count))
            for child in children.prefix(Int(max(count, 0))) {
                guard let record = ProcessRecord.read(child), record.parent == pid, found.insert(record.run).inserted else { continue }
                next.append(child)
            }
        }
        return found
    }
}

/// Tracks only inspected identities. An escaped session ID can be reused after its last member exits.
struct ChatDescendants {
    private struct Membership: Hashable {
        let session: pid_t
        let group: pid_t
    }

    let leader: ProcessRun
    private(set) var runs: Set<ProcessRun> = []
    private(set) var uncertain = false
    private var membership: [Membership: Date] = [:]

    init(leader: ProcessRun) { self.leader = leader }

    mutating func refresh() {
        runs = runs.filter(\.isAlive)
        runs.formUnion(ProcessEnding.descendants(of: leader))
        for child in Array(runs) { runs.formUnion(ProcessEnding.descendants(of: child)) }
        for child in runs {
            let observed = Date()
            guard child.isAlive else { continue }
            let session = getsid(child.pid), group = getpgid(child.pid)
            guard session > 1, group > 1, child.isAlive else { continue }
            membership[Membership(session: session, group: group)] = observed
        }
    }

    mutating func findSessionMembers() {
        var members = [pid_t](repeating: 0, count: 1024)
        for session in Set(membership.keys.map(\.session)).union([leader.pid]) {
            let count = nexo_chat_session_members(session, &members, Int32(members.count))
            guard count >= 0 else {
                uncertain = true
                continue
            }
            for pid in members.prefix(Int(count)) where pid != leader.pid {
                guard let run = ProcessRecord.read(pid)?.run, getsid(pid) == session else { continue }
                let group = getpgid(pid)
                guard run.isAlive else { continue }
                if session == leader.pid || runs.contains(run) {
                    runs.insert(run)
                } else if let seen = membership[Membership(session: session, group: group)], run.start <= seen {
                    runs.insert(run)
                } else {
                    uncertain = true
                }
            }
        }
    }
}
