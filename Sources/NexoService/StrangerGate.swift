import Foundation
import NexoProtocol
import Synchronization

/// Everything that who is not of this build can hear from the service: its version, that it refuses, and whether the attempt
/// to save before ending has failed. It never reaches `ServiceCore`, so it also keeps nothing alive or awake.
final class StrangerGate: Sendable {
    static let maxConnections = 8
    /// Of answers nobody reads.
    private static let queueLimit = 64 << 10

    private let limit: Duration
    private let channels = Mutex<[ObjectIdentifier: Channel]>([:])

    init(limit: Duration = .seconds(30)) {
        self.limit = limit
    }

    /// Returns when the connection is over.
    func serve(_ channel: Channel) async {
        let key = ObjectIdentifier(channel)
        let hasRoom = channels.withLock { channels in
            guard channels.count < Self.maxConnections else { return false }
            channels[key] = channel
            return true
        }
        guard hasRoom else { return channel.close() }
        let expiry = Task {
            try? await Task.sleep(for: limit)
            if !Task.isCancelled { channel.close() }
        }
        while let frame = try? await channel.next(), frame.kind == .control,
              let call = try? Message.readCall(frame.body), let answer = Self.answer(to: call),
              channel.queuedBytes < Self.queueLimit {
            channel.send(answer)
        }
        expiry.cancel()
        channel.close()
        channels.withLock { $0[key] = nil }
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
        guard let event = try? Message.encode(Event.storage(saved: false)) else { return }
        for channel in channels.withLock({ Array($0.values) }) { channel.send(event) }
    }
}
