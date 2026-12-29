import Foundation
@testable import NexoProtocol
import Synchronization

/// Answers a window as the service does, but only with what the test gives it.
final class ScriptedService: Sendable {
    struct Script {
        var terminals: [TerminalState] = []
        /// The connection ends right behind the answer to `list`.
        var closesBehindList = false
        /// Goes out right behind the answer to `list`.
        var behindList: [Event] = []
        /// While true, `open` waits for its answer, and nothing else does.
        var holdsOpening = false
        /// The shell exits right behind the answer to `open`.
        var exitsAtOnce = false
        fileprivate(set) var isOpening = false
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
            let script = script.withLock { $0 }
            await Self.holdMainThread {
                self.send(Session(terminals: script.terminals), call.n, channel)
                for event in script.behindList { self.send(event, channel) }
                if script.closesBehindList { channel.close() }
            }
        case .open(let id, let project, let folder, _, let grid):
            script.withLock { $0.isOpening = true }
            Task {
                while script.withLock({ $0.holdsOpening }) { try? await Task.sleep(for: .milliseconds(10)) }
                let exits = script.withLock { $0.exitsAtOnce }
                await Self.holdMainThread {
                    let state = TerminalState(
                        id: id, project: project, pid: 1, folder: folder, branch: nil, shell: "zsh", agent: nil, program: nil,
                        grid: grid
                    )
                    self.send(state, call.n, channel)
                    if exits { self.send(Event.ended(id), channel) }
                }
                script.withLock { $0.isOpening = false }
            }
        case .inspectFolder(let folder, _): send(FolderReport.ready(path: folder, git: .notChecked), call.n, channel)
        case .clock: send(0, call.n, channel)
        default:
            let refusal = Result<Done, NexoError>.failure(.serviceUnavailable)
            if let frame = try? Message.encode(refusal, n: call.n) { channel.send(frame) }
        }
    }

    private func send<Answer: Encodable>(_ answer: Answer, _ n: Int, _ channel: Channel) {
        if let frame = try? Message.encode(Result<Answer, NexoError>.success(answer), n: n) { channel.send(frame) }
    }

    private func send(_ event: Event, _ channel: Channel) {
        if let frame = try? Message.encode(event) { channel.send(frame) }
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
