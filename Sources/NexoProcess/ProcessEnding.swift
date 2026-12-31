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
    static func endChatGroup(_ leader: pid_t, tracking others: Set<ProcessRun>) -> Bool {
        var others = others
        let ending = ProcessEnding()
        for (signal, limit) in [(SIGTERM, ending.second), (SIGKILL, ending.last)] {
            if let run = ProcessRecord.read(leader)?.run { others.formUnion(descendants(of: run)) }
            for child in Array(others) { others.formUnion(descendants(of: child)) }
            _ = Darwin.kill(-leader, signal)
            for child in others where getpgid(child.pid) != leader { _ = Self.signal(child, signal) }
            if wait(limit, until: {
                nexo_chat_group_live(leader) == 0 && !others.contains(where: \.isAlive)
            }) { return true }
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
