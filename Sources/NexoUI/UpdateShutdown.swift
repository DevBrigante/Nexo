import Foundation
import NexoProtocol

extension NexoClient {
    /// ServiceCore.quit returns busy before attempting to end. With nothing running, end checks its nonnegative
    /// millisecond clock against zero before finishEnding. This cannot end a session but can retry removal
    /// of text files for already closed terminals. No other answer proves the session is idle.
    func runningForUpdate() async throws -> UpdateLoss {
        do {
            let probe = Request.quit(confirmed: [], saving: false, until: 0)
            if case .busy(let programs, let chats) = try await request(probe, as: QuitResult.self, isCancellable: true) {
                return UpdateLoss(programs: programs, chats: chats)
            }
        } catch NexoError.tooLate {
            return UpdateLoss()
        }
        throw NexoError.serviceUnavailable
    }
}

extension ServiceConnection {
    /// Only the service that answered the handshake is eligible. Never start or replace a service for an update.
    func inspectRunningForUpdate(within limit: Duration) async -> UpdateLoss? {
        guard let client else { return nil }
        let result = await Self.race(limit) { try? await client.runningForUpdate() }
        guard self.client === client else { return nil }
        return result ?? nil
    }

    /// Recheck after saving the window, on the same connection and immediately before requesting a saved quit.
    /// The service itself also checks for newly busy terminals and chats after writing its files.
    func endForUpdate(
        _ approved: UpdateLoss, within limit: Duration,
        canEnd: @escaping @MainActor () -> Bool = { true },
        conflicts: @escaping @MainActor () -> [UpdateLoss.Conflict]
    ) async -> UpdateFlow.SaveResult {
        guard let original = client else { return .failed }
        var deferred = false
        let result = await end(within: limit, reconnecting: false) { client, deadline in
            guard client === original else { throw NexoError.tooLate }
            let until = try await client.serviceClock(at: deadline)
            var latest = try await client.runningForUpdate()
            guard !Task.isCancelled, self.client === original, ContinuousClock.now < deadline else {
                throw NexoError.tooLate
            }
            guard canEnd() else {
                deferred = true
                return .busy(latest.programs, chats: latest.chats)
            }
            latest.conflicts = conflicts()
            guard latest == approved else { return .busy(latest.programs, chats: latest.chats) }
            let quit = Request.quit(
                confirmed: latest.programs.map(\.id), chats: latest.chats.map(\.identity), saving: true, until: until
            )
            return try await client.request(quit, as: QuitResult.self)
        }
        if deferred { return .waiting }
        switch result {
        case .ended: return .ended
        case .busy(let programs, let chats):
            return .changed(UpdateLoss(programs: programs, chats: chats, conflicts: conflicts()))
        case .chatNotSaved: return .chatNotSaved
        case .notSaved, .noService, .silent: return .failed
        }
    }
}
