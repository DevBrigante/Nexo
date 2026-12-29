import Dispatch
import Foundation
import NexoProtocol
import Synchronization

/// A service of another build, which a window can only list and end.
@MainActor
protocol OtherService {
    /// What is open in it now. Throws `.channelClosed` when it is gone.
    func hello() async throws(NexoError) -> HelloResponse
    /// Looks once more at what is open, and saves everything and ends only if that is still `accepted`, or nothing. Nothing is
    /// asked after `deadline`, nor when `isWanted` says that the window left. Returns when it is gone, or knows it will stay.
    func end(
        _ accepted: [HelloResponse.Summary], before deadline: ContinuousClock.Instant, while isWanted: @MainActor () -> Bool
    ) async -> OtherServiceEnd
    func close()
}

/// How the request to end went. Only with `gone` something ended.
enum OtherServiceEnd: Equatable, Sendable {
    /// No matter who ended it.
    case gone
    /// What is open is not what the person accepted. `nil` when only the service saw it.
    case changed(HelloResponse?)
    case notSaved
    /// It did not answer, or does not say what is open.
    case kept
}

extension HelloResponse {
    /// The list itself and not its text, which leaves out idle shells, long names and what comes after the sixth program.
    /// Nothing ends without having been in the list the person saw. With nothing open anymore, there is nothing to ask again.
    func isCovered(by accepted: [Summary]) -> Bool { terminals.isEmpty || terminals == accepted }
}

/// From before the check between window and service. It answers to anyone.
struct LegacyService: OtherService {
    let client: NexoClient

    func hello() async throws(NexoError) -> HelloResponse {
        do { return try await client.hello() } catch { throw .channelClosed }
    }

    /// On their way out, the versions before 7 still take connections.
    func end(
        _ accepted: [HelloResponse.Summary], before deadline: ContinuousClock.Instant, while isWanted: @MainActor () -> Bool
    ) async -> OtherServiceEnd {
        do {
            let latest = try await client.hello()
            guard latest.isCovered(by: accepted) else { return .changed(latest) }
            guard !Task.isCancelled, isWanted(), ContinuousClock.now < deadline else { return .kept }
            _ = try await client.request(.shutdownService, as: Done.self)
            await client.waitUntilClosed()
            return .gone
        } catch NexoError.channelClosed {
            return .gone
        } catch NexoError.storageFailed {
            return .notSaved
        } catch {
            return .kept
        }
    }

    func close() { client.close() }
}

/// It tells this window nothing but its version. The system tells the rest, and a signal asks it to end.
final class ProtectedService: OtherService {
    private let process: ProcessToken
    private let version: Int
    private let connect: @Sendable () async throws -> Channel
    private let runningShells: @Sendable (pid_t) throws(NexoError) -> [HelloResponse.Summary]
    private let exit: any DispatchSourceProcess
    private var isGone = false

    /// `onExit` comes when the process is gone, no matter who ended it. Create this while there is a connection to it, so that
    /// the number is still of the same process.
    init(
        _ process: ProcessToken, version: Int, connect: @escaping @Sendable () async throws -> Channel,
        runningShells: @escaping @Sendable (pid_t) throws(NexoError) -> [HelloResponse.Summary],
        onExit: @escaping @MainActor () -> Void
    ) {
        self.process = process
        self.version = version
        self.connect = connect
        self.runningShells = runningShells
        exit = DispatchSource.makeProcessSource(identifier: process.pid, eventMask: .exit, queue: .main)
        exit.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.isGone = true
                onExit()
            }
        }
        exit.activate()
    }

    func hello() async throws(NexoError) -> HelloResponse {
        let pid = process.pid, runningShells = runningShells
        // It looks at every process of every terminal, and may wait for one: never in a thread that others share, nor after
        // them.
        let shells = await withCheckedContinuation { continuation in
            DispatchQueue(label: "nexo.other-service").async {
                continuation.resume(returning: Result { () throws(NexoError) in try runningShells(pid) })
            }
        }
        if isGone { throw .channelClosed }
        // Any other failure does not say that it is gone.
        if kill(pid, 0) != 0 { throw errno == ESRCH ? .channelClosed : .serviceUnavailable }
        return HelloResponse(version: version, terminals: try shells.get())
    }

    func end(
        _ accepted: [HelloResponse.Summary], before deadline: ContinuousClock.Instant, while isWanted: @MainActor () -> Bool
    ) async -> OtherServiceEnd {
        guard !isGone, let channel = try? await connect() else { return isGone ? .gone : .kept }
        let answer = Answer()
        let client = NexoClient(channel: channel) { notice in
            switch notice {
            case .event(.storage(saved: false)): answer.refusal.withLock { $0 = .notSaved }
            case .event(.replacementRefused): answer.refusal.withLock { $0 = .changed(nil) }
            default: break
            }
        }
        defer { client.close() }
        // Another one took its place, and that one was not in the question.
        guard channel.otherProcess == process else { return .gone }
        // At the hello, the service keeps what is open, and ends nothing that came later. Until the end of the request, this
        // connection is what says that this window is still there.
        let answered = await withTaskCancellationHandler {
            (try? await client.hello()) != nil
        } onCancel: {
            client.close()
        }
        guard answered else { return isGone ? .gone : .kept }
        // Only now: what started before the hello is in what the service keeps, and the person may not have seen it.
        let latest: HelloResponse
        do throws(NexoError) { latest = try await hello() } catch { return error == .channelClosed ? .gone : .kept }
        guard latest.isCovered(by: accepted) else { return .changed(latest) }
        // Another window may have asked before this one.
        if let refusal = answer.refusal.withLock({ $0 }) { return refusal }
        // The system may answer after the window has given up, and by then the person went back to those terminals.
        guard !Task.isCancelled, isWanted(), ContinuousClock.now < deadline, !isGone, kill(process.pid, SIGUSR1) == 0 else {
            return isGone ? .gone : .kept
        }
        while !Task.isCancelled {
            if isGone { return .gone }
            if let refusal = answer.refusal.withLock({ $0 }) { return refusal }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return .kept
    }

    func close() { exit.cancel() }

    private final class Answer: Sendable {
        /// Why nothing ended, once the service says it.
        let refusal = Mutex<OtherServiceEnd?>(nil)
    }
}
