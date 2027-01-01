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
        _ accepted: [HelloResponse.Summary], before deadline: ContinuousClock.Instant,
        while isWanted: @escaping @MainActor () -> Bool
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
    /// It did not answer, nobody says what is open, or it has no way to end only what the person accepted.
    case kept
}

extension HelloResponse {
    /// The list itself and not its text, which leaves out idle shells, long names and what comes after the sixth program.
    /// Nothing ends without having been in the list the person saw. With nothing open anymore, there is nothing to ask again.
    func isCovered(by accepted: [Summary]) -> Bool { terminals.isEmpty || terminals == accepted }
}

/// From before the check between window and service. It answers to anyone.
struct LegacyService: OtherService {
    /// They end only what the request names, look again after saving, and give up at a deadline. Their `clock` and `quit` are
    /// the ones of today.
    private static let versionsWithQuit: Set = [7, 8]

    let client: NexoClient
    let version: Int

    func hello() async throws(NexoError) -> HelloResponse {
        do { return try await client.hello() } catch { throw .channelClosed }
    }

    func end(
        _ accepted: [HelloResponse.Summary], before deadline: ContinuousClock.Instant,
        while isWanted: @escaping @MainActor () -> Bool
    ) async -> OtherServiceEnd {
        // Asked again after each answer: it may come after the window has given up, or left.
        let mayAsk: @MainActor () -> Bool = { !Task.isCancelled && isWanted() && ContinuousClock.now < deadline }
        let takesQuit = Self.versionsWithQuit.contains(version)
        do {
            guard takesQuit else { return try await shutDown(while: mayAsk) }
            return try await quit(accepted, before: deadline, while: mayAsk)
        } catch NexoError.channelClosed {
            return .gone
        } catch NexoError.serviceUnavailable {
            // Another window ended it, and it is on its way out.
            await client.waitUntilClosed()
            return .gone
        } catch NexoError.storageFailed {
            if takesQuit { sayOwnVersion() }
            return .notSaved
        } catch {
            return .kept
        }
    }

    /// Never `list`, which would open the shells of a service that has just started.
    private func quit(
        _ accepted: [HelloResponse.Summary], before deadline: ContinuousClock.Instant, while mayAsk: @MainActor () -> Bool
    ) async throws -> OtherServiceEnd {
        // It takes `quit` only from a window of its own version.
        let latest = try await client.hello(as: version)
        guard latest.isCovered(by: accepted) else {
            sayOwnVersion()
            return .changed(latest)
        }
        guard mayAsk() else { return .kept }
        let until = try await client.serviceClock(at: deadline)
        // Without any terminal, it ends only if nothing is running, and otherwise tells where each program is.
        guard mayAsk() else { return .kept }
        if case .busy(let running, _) = try await client.request(.quit(confirmed: [], until: until), as: QuitResult.self) {
            guard running.map(\.summary) == accepted.filter({ $0.program != nil }) else { return .changed(nil) }
            guard mayAsk() else { return .kept }
            let confirmed = Request.quit(confirmed: running.map(\.id), until: until)
            guard try await client.request(confirmed, as: QuitResult.self) == .ended else { return .changed(nil) }
        }
        await client.waitUntilClosed()
        return .gone
    }

    /// A question comes next, for as long as the person takes. Meanwhile the service has nothing to tell this window. When the
    /// list is asked for again, that already says it.
    private func sayOwnVersion() { client.post(.hello(version: protocolVersion)) }

    /// The only request the others have ends whatever is open by the time they read it. So they get it only with nothing
    /// open, and the terminals stay until the person closes them. On their way out, the versions before 7 still take
    /// connections.
    private func shutDown(while mayAsk: @MainActor () -> Bool) async throws -> OtherServiceEnd {
        guard try await client.hello().terminals.isEmpty, mayAsk() else { return .kept }
        _ = try await client.request(.shutdownService, as: Done.self)
        await client.waitUntilClosed()
        return .gone
    }

    func close() { client.close() }
}

private extension RunningProgram {
    /// As `hello` says it.
    var summary: HelloResponse.Summary {
        .init(program: CleanName.clean(program ?? ""), folder: CleanName.withoutControls(folder))
    }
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
        _ accepted: [HelloResponse.Summary], before deadline: ContinuousClock.Instant,
        while isWanted: @escaping @MainActor () -> Bool
    ) async -> OtherServiceEnd {
        guard !isGone, let channel = try? await connect() else { return isGone ? .gone : .kept }
        // A service that was stopped may read the signal only after the time is over, and ends nothing if the window is not
        // there anymore. So it has to find the connection closed before the person is told that nothing ended.
        return await withTaskCancellationHandler {
            await end(accepted, through: channel, before: deadline, while: isWanted)
        } onCancel: {
            channel.closeNow()
        }
    }

    private func end(
        _ accepted: [HelloResponse.Summary], through channel: Channel, before deadline: ContinuousClock.Instant,
        while isWanted: @MainActor () -> Bool
    ) async -> OtherServiceEnd {
        defer { channel.closeNow() }
        let answer = Answer()
        let client = NexoClient(channel: channel) { notice in
            switch notice {
            case .event(.storage(saved: false)): answer.refusal.withLock { $0 = .notSaved }
            case .event(.replacementRefused): answer.refusal.withLock { $0 = .changed(nil) }
            default: break
            }
        }
        // Another one took its place, and that one was not in the question.
        guard channel.otherProcess == process else { return .gone }
        // At the hello, the service keeps what is open, and ends nothing that came later. Until the end of the request, this
        // connection is what says that this window is still there.
        guard (try? await client.hello()) != nil else { return isGone ? .gone : .kept }
        // Only now: what started before the hello is in what the service keeps, and the person may not have seen it.
        let latest: HelloResponse
        do throws(NexoError) { latest = try await hello() } catch { return error == .channelClosed ? .gone : .kept }
        guard latest.isCovered(by: accepted) else { return .changed(latest) }

        // From here to the signal nothing waits, so nothing changes in this window. The system may have answered after it gave
        // up, and by then the person went back to those terminals.
        guard !Task.isCancelled, isWanted(), ContinuousClock.now < deadline else { return isGone ? .gone : .kept }
        // What the service said so far was to another window. If that is still on its way, it passes for the answer to this
        // one, and the person is only asked again.
        answer.refusal.withLock { $0 = nil }
        // While the service holds its side of the connection, the number is of no other process. If it let go, it is leaving.
        if !isGone, channel.peerIsConnected, kill(process.pid, SIGUSR1) != 0 { return errno == ESRCH ? .gone : .kept }
        while !Task.isCancelled {
            if isGone { return .gone }
            if let refusal = answer.refusal.withLock({ $0 }) { return refusal }
            // The service may not have read the signal yet. With the connection over, it ends nothing.
            guard isWanted() else { return .kept }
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
