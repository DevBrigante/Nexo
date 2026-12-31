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

    /// The keeper holds the leader PID until reaping. Its parent must rely on verified identities instead.
    static func endChat(_ leader: ProcessRun, tracking tracked: ChatDescendants, holdsPID: Bool) -> Bool {
        var tracked = tracked
        let ending = ProcessEnding()
        for (signal, limit) in [(SIGTERM, ending.second), (SIGTERM, ending.kill), (SIGKILL, ending.last)] {
            tracked.refresh(holdsLeaderPID: holdsPID)
            if holdsPID { _ = Darwin.kill(-leader.pid, signal) }
            for child in tracked.runs.union([leader]) {
                if holdsPID && getpgid(child.pid) == leader.pid { continue }
                if nexo_chat_same_user(child.pid) == 1 { _ = Self.signal(child, signal) }
            }
            if wait(limit, until: {
                (!holdsPID || nexo_chat_group_live(leader.pid) == 0) &&
                !leader.isAlive && !tracked.runs.contains(where: \.isAlive)
            }) {
                tracked.refresh(holdsLeaderPID: holdsPID)
                if !tracked.runs.contains(where: \.isAlive) { return !tracked.uncertain }
            }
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

    mutating func refresh(holdsLeaderPID: Bool) {
        runs = runs.filter(\.isAlive)
        runs.formUnion(ProcessEnding.descendants(of: leader))
        for child in Array(runs) { runs.formUnion(ProcessEnding.descendants(of: child)) }

        var anchored: Set<pid_t> = []
        let leaderObserved = Date()
        if holdsLeaderPID || leader.isAlive { anchored.insert(leader.pid) }
        for child in runs {
            let observed = Date()
            guard child.isAlive, nexo_chat_same_user(child.pid) == 1 else { continue }
            let session = getsid(child.pid), group = getpgid(child.pid)
            guard session > 1, group > 1, child.isAlive else { continue }
            anchored.insert(session)
            membership[Membership(session: session, group: group)] = observed
        }
        if anchored.contains(leader.pid) {
            membership[Membership(session: leader.pid, group: leader.pid)] = leaderObserved
        }
        guard !membership.isEmpty else { return }

        let sessions = Set(membership.keys.map(\.session))
        var members = [pid_t](repeating: 0, count: 4096)
        let count = nexo_chat_snapshot(&members, Int32(members.count))
        guard count >= 0 else {
            uncertain = true
            return
        }
        var occupied: Set<pid_t> = []
        for pid in members.prefix(Int(count)) where pid != leader.pid {
            let session = getsid(pid)
            guard sessions.contains(session), let run = ProcessRecord.read(pid)?.run else { continue }
            let group = getpgid(pid)
            guard getsid(pid) == session, run.isAlive else { continue }
            occupied.insert(session)
            if runs.contains(run) { continue }

            // A live verified member keeps the session number reserved. Only such a witness
            // can authorize a newer member. For an orphaned session retain the conservative cutoff.
            let liveWitness = anchored.contains(session) && (session == leader.pid ? holdsLeaderPID || leader.isAlive :
                runs.contains(where: { $0.isAlive && getsid($0.pid) == session && $0.isAlive }))
            let observedGroup = membership[Membership(session: session, group: group)]
            let latestStart = (observedGroup ?? Date()).addingTimeInterval(1)
            if liveWitness && run.start <= latestStart {
                runs.insert(run)
            } else if let seen = observedGroup, run.start <= seen {
                runs.insert(run)
            } else {
                uncertain = true
            }
        }
        membership = membership.filter { occupied.contains($0.key.session) || anchored.contains($0.key.session) }
    }
}
