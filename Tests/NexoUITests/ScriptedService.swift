import Foundation
@testable import NexoProtocol
import Synchronization

/// Answers a window as the service does, but only with what the test gives it.
final class ScriptedService: Sendable {
    struct Script {
        var terminals: [TerminalState] = []
        var previous = Session.Previous.ok
        /// The connection ends right behind the answer to `list`.
        var closesBehindList = false
        /// Go out right before and right behind the answer to `list`.
        var aheadOfList: [Event] = []
        var behindList: [Event] = []
        /// While true, `list` waits for its answer, and nothing else does.
        var holdsList = false
        fileprivate(set) var isListing = false
        /// The wires that the window cut.
        fileprivate(set) var cutWires: [UUID] = []
        /// While true, `open` waits for its answer, and nothing else does.
        var holdsOpening = false
        /// The shell exits right behind the answer to `open`.
        var exitsAtOnce = false
        fileprivate(set) var isOpening = false
        /// What the window said to each question of an agent.
        fileprivate(set) var handoffAnswers: [UUID: Bool] = [:]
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
        case .list, .listKeeping:
            let script = script.withLock { $0 }
            guard !script.closesBehindList else {
                // Both reach the window before its main thread goes on, as on a busy Mac. Which one it takes first is up to
                // the system, and it has to do well with either.
                return await MainActor.run {
                    self.send(Session(terminals: script.terminals, previous: script.previous), call.n, channel)
                    channel.close()
                    usleep(200_000)
                }
            }
            guard script.holdsList else { return list(script, call.n, channel) }
            self.script.withLock { $0.isListing = true }
            Task {
                while self.script.withLock({ $0.holdsList }) { try? await Task.sleep(for: .milliseconds(10)) }
                list(script, call.n, channel)
            }
        case .open(let id, let project, let folder, _, _, let grid, _):
            script.withLock { $0.isOpening = true }
            Task {
                while script.withLock({ $0.holdsOpening }) { try? await Task.sleep(for: .milliseconds(10)) }
                let state = TerminalState(
                    id: id, project: project, pid: 1, folder: folder, branch: nil, shell: "zsh", agent: nil, program: nil,
                    grid: grid
                )
                send(state, call.n, channel)
                if script.withLock({ $0.exitsAtOnce }) { send(Event.ended(id), channel) }
                script.withLock { $0.isOpening = false }
            }
        case .inspectFolder(let folder, _): send(FolderReport.ready(path: folder, git: .notChecked), call.n, channel)
        case .disconnectWire(let id):
            script.withLock { $0.cutWires.append(id) }
            send(WireCut(), call.n, channel)
        case .clock: send(0, call.n, channel)
        case .answerHandoff(let id, let allow):
            script.withLock { $0.handoffAnswers[id] = allow }
            send(Done(), call.n, channel)
        default:
            let refusal = Result<Done, NexoError>.failure(.serviceUnavailable)
            if let frame = try? Message.encode(refusal, n: call.n) { channel.send(frame) }
        }
    }

    private func list(_ script: Script, _ n: Int, _ channel: Channel) {
        for event in script.aheadOfList { send(event, channel) }
        send(Session(terminals: script.terminals, previous: script.previous), n, channel)
        for event in script.behindList { send(event, channel) }
    }

    private func send<Answer: Encodable>(_ answer: Answer, _ n: Int, _ channel: Channel) {
        if let frame = try? Message.encode(Result<Answer, NexoError>.success(answer), n: n) { channel.send(frame) }
    }

    private func send(_ event: Event, _ channel: Channel) {
        if let frame = try? Message.encode(event) { channel.send(frame) }
    }
}
