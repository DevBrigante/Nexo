import Dispatch
import Foundation
import NexoProcess
import NexoProtocol

/// What `nexo codex` asks in the socket of the agents. Nothing that it says is taken for true: the terminal comes from the process
/// that asks, and each of the others has to be a child of the one before.
struct CodexDoor: Sendable {
    private static let looking = DispatchQueue(label: "nexo.codex-check", attributes: .concurrent)

    private let core: ServiceCore
    private let peer: @Sendable (Channel) -> ProcessToken?

    init(_ core: ServiceCore, _ peer: @escaping @Sendable (Channel) -> ProcessToken?) {
        self.core = core
        self.peer = peer
    }

    func answer(_ frame: Frame, _ channel: Channel) async -> CodexAnswer {
        do throws(AgentFailure) {
            guard let codex = core.codex else { throw AgentFailure(.unavailable) }
            let request = AgentMessage.readCodexRequest(frame)
            // Whoever is not in a terminal hears only that, as in the other requests.
            guard case .success(let request) = request else {
                _ = try await place(of: channel)
                throw try failure(of: request)
            }
            switch request {
            case .open:
                let place = try await place(of: channel)
                guard codex.prepare(), let name = await core.openCodex(at: place) else { throw AgentFailure(.unavailable) }
                return .opened(name: name)
            case .serve(let name, let server):
                let (link, keeper) = try await keeper(of: name, channel)
                guard let record = ProcessRecord.read(server), record.parent == keeper.pid, record.terminal == nil else {
                    throw AgentFailure(.unrecognized)
                }
                // It takes a while, and whoever watches over it may be killed meanwhile.
                guard await core.startCodex(name, keeper: keeper, server: record.run) else { throw AgentFailure(.unavailable) }
                let found = await check(codex, link.name, record.run)
                // Whoever asked already opened Codex without this.
                guard !Task.isCancelled else { throw AgentFailure(.unavailable) }
                switch found {
                case .works(let program):
                    guard await core.linkCodex(name, keeper: keeper, server: record.run, program: program) else {
                        throw AgentFailure(.unavailable)
                    }
                    return .done
                case .unchecked:
                    // Why nothing of this Codex can be sent, for who asks later.
                    await core.giveUpCodex(name)
                    return .unchecked
                case .late, .lost: throw AgentFailure(.unavailable)
                }
            case .giveUp(let name):
                _ = try await keeper(of: name, channel)
                await core.giveUpCodex(name)
                return .done
            }
        } catch {
            return .refused(error.reason)
        }
    }

    private func failure(of request: Result<CodexRequest, AgentFailure>) throws(AgentFailure) -> AgentFailure {
        if case .failure(let failure) = request { failure } else { AgentFailure(.invalidRequest) }
    }

    private func place(of channel: Channel) async throws(AgentFailure) -> AgentCaller.Place {
        let shells = await core.shells()
        guard let peer = peer(channel), let place = try? AgentCaller.place(of: peer.pid, among: shells),
              // In between, the number was of the same process, with the same program.
              self.peer(channel) == peer else { throw AgentFailure(.unrecognized) }
        return place
    }

    /// Who asks has no terminal, and has to be a child of the one that opened this link there.
    private func keeper(of name: String, _ channel: Channel) async throws(AgentFailure) -> (CodexLink, ProcessRun) {
        guard let link = await core.codex(named: name), let peer = peer(channel), let record = ProcessRecord.read(peer.pid),
              record.parent == link.interface.pid, record.terminal == nil, link.interface.isAlive,
              link.keeper == nil || link.keeper == record.run, self.peer(channel) == peer
        else { throw AgentFailure(.unrecognized) }
        return (link, record.run)
    }

    /// Ends when whoever asked leaves.
    private func check(_ codex: CodexServers, _ name: String, _ server: ProcessRun) async -> CodexServers.Check {
        let stop = GitCommand.Stop()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                Self.looking.async {
                    answer.resume(returning: codex.check(name, server: server, until: .init(awakeFor: CodexLimits.check), stop: stop))
                }
            }
        } onCancel: {
            stop.ask()
        }
    }
}
