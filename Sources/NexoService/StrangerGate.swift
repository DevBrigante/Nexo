import Foundation
import NexoProtocol
import Synchronization

/// Everything that who is not of this build can hear from the service: its version, that it refuses, and why it did not end
/// when asked to: something is open that the window had not seen, or could not be saved. From `ServiceCore` it only takes what
/// is open at the first hello, to know later what that window may end. None of it goes out, and it keeps nothing alive or
/// awake.
final class StrangerGate: Sendable {
    static let maxConnections = 8
    /// Of answers nobody reads.
    private static let queueLimit = 64 << 10

    private let limit: Duration
    private struct Connection {
        let channel: Channel
        let expires: ContinuousClock.Instant
        /// `nil` until the first hello.
        var snapshot: ServiceCore.ReplacementSnapshot?

        /// Also before `serve` notices that it is over.
        var isLive: Bool { ContinuousClock.now < expires && channel.peerIsConnected }
    }

    private let channels = Mutex<[ObjectIdentifier: Connection]>([:])

    init(limit: Duration = .seconds(30)) {
        self.limit = limit
    }

    /// Returns when the connection is over.
    func serve(_ channel: Channel, at core: ServiceCore) async {
        let key = ObjectIdentifier(channel)
        let hasRoom = channels.withLock { channels in
            guard channels.count < Self.maxConnections else { return false }
            channels[key] = Connection(channel: channel, expires: ContinuousClock.now + limit)
            return true
        }
        guard hasRoom else { return channel.close() }
        defer {
            channels.withLock { $0[key] = nil }
            channel.close()
        }
        let expiry = Task {
            try? await Task.sleep(for: limit)
            if !Task.isCancelled { channel.close() }
        }
        while let frame = try? await channel.next(), frame.kind == .control,
              let call = try? Message.readCall(frame.body), let answer = Self.answer(to: call),
              channel.queuedBytes < Self.queueLimit {
            // Before the answer, which is what the window waits for to look at what is open. Only once: another hello does not
            // take in what started meanwhile.
            if case .hello? = call.request, channels.withLock({ $0[key]?.snapshot == nil }) {
                let snapshot = await core.replacementSnapshot()
                channels.withLock { channels in
                    if var connection = channels[key] {
                        connection.snapshot = snapshot
                        channels[key] = connection
                    }
                }
            }
            channel.send(answer)
        }
        expiry.cancel()
    }

    /// What was open at the hello of each connection that is still there. A window that gave up has let go of its own.
    func snapshots() -> [ServiceCore.ReplacementSnapshot] {
        channels.withLock { channels in channels.values.filter(\.isLive).compactMap(\.snapshot) }
    }

    private static func answer(to call: Message.Call) -> Frame? {
        switch call.request {
        case .hello:
            let hello = HelloResponse(version: protocolVersion, terminals: [])
            return try? Message.encode(Result<HelloResponse, NexoError>.success(hello), n: call.n)
        case nil: return try? Message.encode(Result<Done, NexoError>.failure(.unknownRequest), n: call.n)
        case _?: return try? Message.encode(Result<Done, NexoError>.failure(.versionMismatch), n: call.n)
        }
    }

    /// A window of another build asked the service to end, and something could not be saved: nothing ended.
    func endFailed() {
        tell(.storage(saved: false))
    }

    /// What is open is not what the window saw: nothing ended.
    func endRefused() {
        tell(.replacementRefused)
    }

    /// Who has not said hello has asked for nothing. The others all hear it: the signal does not say who sent it.
    private func tell(_ event: Event) {
        guard let frame = try? Message.encode(event) else { return }
        let asking = channels.withLock { $0.values.filter { $0.snapshot != nil }.map(\.channel) }
        for channel in asking { channel.send(frame) }
    }
}
