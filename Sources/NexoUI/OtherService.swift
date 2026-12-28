import Dispatch
import Foundation
import NexoProtocol
import Synchronization

/// A service of another build, which a window can only list and end.
@MainActor
protocol OtherService {
    /// What is open in it now. Throws `.channelClosed` when it is gone.
    func hello() async throws(NexoError) -> HelloResponse
    /// Saves everything and ends, or fails with `.storageFailed` and ends nothing. Returns when it is gone, which is also
    /// when it fails with `.channelClosed`.
    func end() async -> Result<Void, NexoError>
    func close()
}

/// From before the check between window and service. It answers to anyone.
struct LegacyService: OtherService {
    let client: NexoClient

    func hello() async throws(NexoError) -> HelloResponse {
        do { return try await client.hello() } catch { throw .channelClosed }
    }

    /// On their way out, the versions before 7 still take connections.
    func end() async -> Result<Void, NexoError> {
        do {
            _ = try await client.request(.shutdownService, as: Done.self)
            await client.waitUntilClosed()
            return .success(())
        } catch {
            return .failure(error as? NexoError ?? .invalidResponse)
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

    func end() async -> Result<Void, NexoError> {
        guard !isGone, let channel = try? await connect() else {
            return .failure(isGone ? .channelClosed : .serviceUnavailable)
        }
        let answer = Answer()
        let client = NexoClient(channel: channel) { notice in
            if case .event(.storage(saved: false)) = notice { answer.couldNotSave.withLock { $0 = true } }
        }
        defer { client.close() }
        // Another one took its place, and that one was not in the question.
        guard channel.otherProcess == process else { return .failure(.channelClosed) }
        // After the answer, the service knows whom to tell that it could not save.
        let answered = await withTaskCancellationHandler {
            (try? await client.hello()) != nil
        } onCancel: {
            client.close()
        }
        // The answer may come after the window has given up, and by then the person went back to those terminals.
        guard answered, !Task.isCancelled, !isGone, kill(process.pid, SIGUSR1) == 0 else {
            return .failure(isGone ? .channelClosed : .serviceUnavailable)
        }
        while !Task.isCancelled {
            if isGone { return .success(()) }
            if answer.couldNotSave.withLock({ $0 }) { return .failure(.storageFailed) }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return .failure(.serviceUnavailable)
    }

    func close() { exit.cancel() }

    private final class Answer: Sendable {
        let couldNotSave = Mutex(false)
    }
}
