import CNexoPosix
import Dispatch
import Foundation
import NexoProcess
import NexoProtocol

/// Watches over the server of one Codex, from a session of its own: starts it, puts another in its place when it crashes, and
/// ends it when Codex is gone, however it went away.
struct CodexKeeper {
    /// What whoever started it hears, once.
    enum Report: UInt8 {
        case linked = 1, unchecked, refused
    }

    struct Limits {
        var crashes = 3
        /// For the first server to be linked.
        var start = CodexLimits.start
        var ending = ProcessEnding()
    }

    let interface: ProcessRun
    var limits = Limits()
    /// Starts one, as a child of this process.
    var start: () -> ProcessRun?
    /// Asks the service to link this one. Blocks until it answers.
    var link: @Sendable (ProcessRun) -> Report
    /// What a dead one left.
    var clean: () -> Void
    var report: (Report) -> Void
    /// Until one of these exits, someone asks this process to leave, or a moment goes by.
    var pause: ([ProcessRun]) -> Void
    var isAskedToLeave: () -> Bool

    /// Returns with nothing of the server left.
    func run() {
        guard interface.isAlive, var server = start() else { return report(.refused) }
        // What it started, as last seen. Installed by npm, the one with the socket is there, and outlives a launcher that is killed.
        var below: Set<ProcessRun> = []
        func look() {
            let found = ProcessEnding.descendants(of: server)
            if server.isAlive { below = found }
        }
        defer {
            limits.ending.end(server, and: below) { Self.reap(server) }
            clean()
        }
        // Before Codex is there: without a link, there is no reason for a server.
        let answer = Slot<Report>(), first = server
        Thread.detachNewThread { [link] in answer.set(link(first)) }
        let end = SuspendingClock.now + limits.start
        while answer.value == nil, interface.isAlive, !isAskedToLeave(), SuspendingClock.now < end {
            Self.reap(server)
            // It refused the options, or is of a version that does not have them.
            guard server.isAlive else { return report(.unchecked) }
            look()
            pause([interface])
        }
        guard interface.isAlive, !isAskedToLeave() else { return report(.refused) }
        // One that took too long says nothing of the version, and may still answer the service later. By then it is gone.
        guard answer.value == .linked else { return report(answer.value ?? .refused) }
        report(.linked)

        var crashes = 0
        while interface.isAlive, !isAskedToLeave() {
            Self.reap(server)
            look()
            if !server.isAlive {
                crashes += 1
                // The next one needs its place.
                limits.ending.end(server, and: below)
                below = []
                clean()
                guard crashes <= limits.crashes, let next = start() else { return }
                server = next
                // Codex goes on with it whatever the service says.
                Thread.detachNewThread { [link] in _ = link(next) }
            }
            pause([interface, server])
        }
    }

    private static func reap(_ run: ProcessRun) { waitpid(run.pid, nil, WNOHANG) }
}

/// Something that another thread brings.
final class Slot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var found: Value?
    var value: Value? { lock.withLock { found } }
    func set(_ new: Value) { lock.withLock { found = new } }
}

/// Blocks this thread until `work` ends. `nil` past the limit, whatever `work` is still stuck in: the person waits for Codex.
func waiting<Value: Sendable>(within limit: Duration, for work: @escaping @Sendable () async -> Value) -> Value? {
    let found = Slot<Value>(), isDone = DispatchSemaphore(value: 0)
    let task = Task.detached {
        found.set(await work())
        isDone.signal()
    }
    guard isDone.wait(timeout: .now() + limit / .seconds(1)) == .success else {
        task.cancel()
        return nil
    }
    return found.value
}
