import Foundation
@testable import NexoProtocol
import Synchronization

/// Answers a window as the service does, but only with what the test gives it.
final class ScriptedService: Sendable {
    struct Script {
        var terminals: [TerminalState] = []
        /// The connection ends right behind the answer to `list`.
        var closesBehindList = false
    }

    let script = Mutex(Script())

    @Sendable func connect() throws -> Channel {
        let (windowSide, serviceSide) = try TestService.pair()
        Task {
            while let frame = try? await serviceSide.next() {
                guard frame.kind == .control, let call = try? Message.readCall(frame.body) else { continue }
                await answer(call, serviceSide)
            }
        }
        return windowSide
    }

    private func answer(_ call: Message.Call, _ channel: Channel) async {
        switch call.request {
        case .hello: send(HelloResponse(version: protocolVersion, terminals: []), call.n, channel)
        case .appearance, .detach: send(Done(), call.n, channel)
        case .list:
            let (terminals, closes) = script.withLock { ($0.terminals, $0.closesBehindList) }
            await Self.holdMainThread {
                self.send(Session(terminals: terminals), call.n, channel)
                if closes { channel.close() }
            }
        default:
            let refusal = Result<Done, NexoError>.failure(.serviceUnavailable)
            if let frame = try? Message.encode(refusal, n: call.n) { channel.send(frame) }
        }
    }

    private func send<Answer: Encodable>(_ answer: Answer, _ n: Int, _ channel: Channel) {
        if let frame = try? Message.encode(Result<Answer, NexoError>.success(answer), n: n) { channel.send(frame) }
    }

    /// All that is sent meanwhile reaches the window before its main thread goes on, as on a busy Mac. A window that handles
    /// it in order passes whatever this takes.
    private static func holdMainThread(_ work: @escaping @Sendable () -> Void) async {
        await MainActor.run {
            work()
            usleep(200_000)
        }
    }
}
