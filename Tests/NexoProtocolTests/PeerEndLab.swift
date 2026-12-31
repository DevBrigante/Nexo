import Foundation
@testable import NexoProtocol
import NexoTestSupport
import Synchronization
import Testing

/// A laboratory: how often the end of a connection gets lost, with the peer of the tests as it was and as it is, and with the
/// channel of the app.
@Suite(.serialized, .timeLimit(.minutes(15))) struct PeerEndLab {
    private final class Counts: Sendable { let values = Mutex<[String: Int]>([:]) }

    private static func pair() throws -> (Int32, Int32) {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        return (ends[0], ends[1])
    }

    private static func within(_ limit: Duration, _ condition: () -> Bool) async -> Bool {
        let end = SuspendingClock.now + limit
        while SuspendingClock.now < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }

    /// The second half of `the expected program is accepted on both sides`. The two kinds take turns, in the same minutes.
    @Test func `the peer of the tests`() async throws {
        let program = try #require(builtProgram("fake-peer")), hash = try #require(CodeHash.ofFile(program))
        let own = try #require(CodeHash.ofSelf())
        let counts = Counts()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                group.addTask {
                    let end = SuspendingClock.now + .seconds(240)
                    var round = 0
                    while round < 3000, SuspendingClock.now < end {
                        round += 1
                        let kind = round % 2 == 0 ? "before" : "after"
                        // Either end may be the one that comes first in memory, and the end of the connection sweeps over the
                        // moment the service starts to wait for it.
                        let ends = try Self.pair(), (near, far) = round / 2 % 2 == 0 ? ends : (ends.1, ends.0)
                        let delay = UInt64(round / 4 % 100) * 5000
                        defer { close(near) }
                        let service = try ChildProcess(
                            program, ["service", own.hex, "60"], descriptors: [far],
                            environment: ["NEXO_LAB_BLOCKING": kind == "before" ? "1" : "0"]
                        )
                        close(far)
                        guard await Self.within(.seconds(60), { ProcessToken(peerOf: near)?.pid == service.pid }) else {
                            counts.values.withLock { $0["\(kind) not started", default: 0] += 1 }
                            continue
                        }
                        guard try await PeerCheck(expected: hash, limit: .seconds(60)).confirmAsWindow(near) == .sameBuild else {
                            counts.values.withLock { $0["\(kind) refused", default: 0] += 1 }
                            continue
                        }
                        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start < delay {}
                        let result = shutdown(near, SHUT_WR), reason = result < 0 ? errno : 0
                        let left = await Self.within(.seconds(5)) { service.exitCode() != nil }
                        let kindOfEnd = !left ? "lost" : service.exitCode() == 0 ? "ended" : "ended badly"
                        counts.values.withLock { $0["\(kind) \(kindOfEnd)", default: 0] += 1 }
                        if !left { print("LAB \(kind) lost: rc=\(result) errno=\(reason) delay=\(delay / 1000)us swapped=\(round / 2 % 2)") }
                    }
                }
            }
            try await group.waitForAll()
        }
        print("RESULT peer \(counts.values.withLock { $0.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") })")
    }

    private enum Way: String, CaseIterable { case shutWrite, shutBoth, close, channelClose, channelCloseNow }

    /// The channel starts to read as the other side ends, or a little before.
    @Test func `the channel of the app`() async throws {
        for way in Way.allCases {
            var lost = 0, failed = 0, round = 0
            while round < 20000, lost < 10 {
                round += 1
                let (near, far) = try Self.pair()
                let other = way == .channelClose || way == .channelCloseNow ? Channel(descriptor: near, inputLimit: 1 << 10) : nil
                let channel = Channel(descriptor: far, inputLimit: 1 << 10)
                let hasEnded = Mutex(false)
                let waiting = Task {
                    let frame = try? await channel.next()
                    hasEnded.withLock { $0 = frame == nil }
                }
                let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), delay = UInt64(round % 200) * 200
                while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start < delay {}
                switch way {
                case .shutWrite: if shutdown(near, SHUT_WR) != 0 { failed += 1 }
                case .shutBoth: if shutdown(near, SHUT_RDWR) != 0 { failed += 1 }
                case .close: Darwin.close(near)
                case .channelClose: other?.close()
                case .channelCloseNow: other?.closeNow()
                }
                let spin = SuspendingClock.now + .milliseconds(5)
                while !hasEnded.withLock({ $0 }), SuspendingClock.now < spin { await Task.yield() }
                if !hasEnded.withLock({ $0 }), await !Self.within(.seconds(2), { hasEnded.withLock { $0 } }) {
                    lost += 1
                    print("LAB channel \(way) lost in round \(round), still connected: \(channel.peerIsConnected)")
                    channel.close()
                }
                await waiting.value
                if way == .shutWrite || way == .shutBoth { Darwin.close(near) }
            }
            print("RESULT channel \(way.rawValue) rounds=\(round) lost=\(lost) failed_ends=\(failed)")
            #expect(lost == 0)
        }
    }
}
