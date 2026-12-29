import Foundation
import NexoProtocol
import Synchronization

/// Runs the integrations away from the queue of the terminals. A repository that is making a worktree integrates nothing
/// meanwhile, and the other way around.
final class WorktreeIntegrator: Sendable {
    private struct State {
        /// Of the ones that may still be stopped, or that are past that.
        var stops: [UUID: GitCommand.Stop] = [:]
        var writing: Set<UUID> = []
        var isEnding = false
    }

    private let git: GitCommand?
    private let maker: WorktreeMaker
    private let limits: WorktreeIntegration.Limits
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "nexo.integration", attributes: .concurrent)

    init(git: GitCommand?, maker: WorktreeMaker, limits: WorktreeIntegration.Limits = WorktreeIntegration.Limits()) {
        self.git = git
        self.maker = maker
        self.limits = limits
    }

    /// Something is being written, and the service has to wait for it.
    var isWriting: Bool { state.withLock { !$0.writing.isEmpty } }

    /// For good. Nothing starts to write after this, and what is already being written goes to its end.
    func stop() {
        let stops = state.withLock { state in
            state.isEnding = true
            return Array(state.stops.values)
        }
        stops.forEach { $0.ask() }
    }

    /// With `choices`, the ones of the person for each file in conflict. `stop` cancels this one, and does nothing after it
    /// starts to write. `busyFolders` tells where the terminals run a program, from any thread, and may block it.
    func integrate(
        _ plan: WorktreeIntegrationPlan, choosing choices: [ConflictChoice]? = nil, stop: GitCommand.Stop = GitCommand.Stop(),
        busyFolders: @escaping @Sendable () -> [String] = { [] }
    ) async -> IntegrationOutcome {
        guard let git else { return .problem(.failed) }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: integrate(plan, choices, git, stop, busyFolders)) }
        }
    }

    /// Changes nothing, and waits for nothing that does.
    func readConflict(_ query: ConflictQuery, stop: GitCommand.Stop = GitCommand.Stop()) async -> ConflictReport {
        guard let git else { return .problem(.failed) }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                let report = following(stop) { _ -> ConflictReport in
                    guard let repository = WorktreeCreation.Repository(project: query.plan.project) else { return .problem(.notRepository) }
                    let integration = WorktreeIntegration(
                        git: git, plan: query.plan, limits: limits, stop: stop, busyFolders: { [] }, mayWrite: { false }
                    )
                    return integration.read(query.path, in: repository)
                }
                continuation.resume(returning: report ?? .problem(.cancelled))
            }
        }
    }

    /// With the end of the service asking it to stop too. `nil` when that already came.
    private func following<Value>(_ stop: GitCommand.Stop, _ work: (UUID) -> Value) -> Value? {
        let id = UUID()
        guard state.withLock({ state in
            guard !state.isEnding else { return false }
            state.stops[id] = stop
            return true
        }) else { return nil }
        defer {
            state.withLock {
                $0.stops[id] = nil
                $0.writing.remove(id)
            }
        }
        return work(id)
    }

    private func integrate(
        _ plan: WorktreeIntegrationPlan, _ choices: [ConflictChoice]?, _ git: GitCommand, _ stop: GitCommand.Stop,
        _ busyFolders: @escaping () -> [String]
    ) -> IntegrationOutcome {
        guard let repository = WorktreeCreation.Repository(project: plan.project) else { return .problem(.notRepository) }
        return following(stop) { id in
            let integration = WorktreeIntegration(
                git: git, plan: plan, choices: choices, limits: limits, stop: stop, busyFolders: busyFolders
            ) { [self] in
                state.withLock { state in
                    guard !state.isEnding, !stop.isAsked else { return false }
                    state.writing.insert(id)
                    return true
                }
            }
            return maker.holding(repository.records.common) { integration.integrate(in: repository) } ?? .problem(.gitBusy)
        } ?? .problem(.cancelled)
    }
}
