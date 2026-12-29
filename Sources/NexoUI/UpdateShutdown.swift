import Foundation
import NexoProtocol

extension NexoClient {
    /// ServiceCore.quit returns busy before attempting to end. With no programs, end checks its nonnegative
    /// millisecond clock against zero before finishEnding. This cannot end a session but can retry removal
    /// of text files for already closed terminals. No other answer proves the session is idle.
    func programsForUpdate() async throws -> [RunningProgram] {
        do {
            let probe = Request.quit(confirmed: [], saving: false, until: 0)
            if case .busy(let programs) = try await request(probe, as: QuitResult.self, isCancellable: true) {
                return programs
            }
        } catch NexoError.tooLate {
            return []
        }
        throw NexoError.serviceUnavailable
    }
}

extension ServiceConnection {
    /// Only the service that answered the handshake is eligible. Never start or replace a service for an update.
    func inspectProgramsForUpdate(within limit: Duration) async -> [RunningProgram]? {
        guard let client else { return nil }
        let result = await Self.race(limit) { try? await client.programsForUpdate() }
        guard self.client === client else { return nil }
        return result ?? nil
    }

    /// Recheck after saving the window, on the same connection and immediately before requesting a saved quit.
    /// The service itself also checks for newly busy terminals after writing its files.
    func endForUpdate(
        _ approved: UpdateLoss, within limit: Duration,
        canEnd: @escaping @MainActor () -> Bool = { true },
        conflicts: @escaping @MainActor () -> [UpdateLoss.Conflict]
    ) async -> UpdateFlow.SaveResult {
        guard let original = client else { return .failed(noSpace: false) }
        var deferred = false
        let result = await end(within: limit, reconnecting: false) { client, deadline in
            guard client === original else { throw NexoError.tooLate }
            let until = try await client.serviceClock(at: deadline)
            let programs = try await client.programsForUpdate()
            guard !Task.isCancelled, self.client === original, ContinuousClock.now < deadline else {
                throw NexoError.tooLate
            }
            guard programs == approved.programs, conflicts() == approved.conflicts else { return .busy(programs) }
            guard canEnd() else {
                deferred = true
                return .busy(programs)
            }
            let quit = Request.quit(confirmed: programs.map(\.id), saving: true, until: until)
            return try await client.request(quit, as: QuitResult.self)
        }
        if deferred { return .waiting }
        switch result {
        case .ended: return .ended
        case .busy(let programs): return .changed(UpdateLoss(programs: programs, conflicts: conflicts()))
        case .notSaved, .noService, .silent: return .failed(noSpace: false)
        }
    }
}
