import Foundation

/// The side of `nexo-mcp` and of `nexo codex` in the socket of the agents. The service finds out by itself who is asking: nothing
/// here says it.
public struct AgentDoorClient: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// Nexo is not open.
        case notRunning
        /// Whoever answers is not the service of this very app.
        case notConfirmed
        case late
        case lost
    }

    private let address: ServiceAddress
    private let service: CodeHash?

    /// `address` only says where to look. `service` is who has to be there, and without it nobody is.
    public init(address: ServiceAddress, service: CodeHash?) {
        self.address = address
        self.service = service
    }

    /// Cancelling the task ends the connection, and the service then stops waiting for the person.
    public func ask(_ request: AgentRequest, within limit: Duration) async -> Result<AgentAnswer, Failure> {
        guard let frame = try? AgentMessage.encode(request) else { return .failure(.lost) }
        return await send(frame, within: limit).flatMap { AgentMessage.readAnswer($0).map(Result.success) ?? .failure(.lost) }
    }

    /// The same, for `nexo codex`.
    public func ask(_ request: CodexRequest, within limit: Duration) async -> Result<CodexAnswer, Failure> {
        guard let frame = try? AgentMessage.encode(request) else { return .failure(.lost) }
        return await send(frame, within: limit).flatMap { AgentMessage.readCodexAnswer($0).map(Result.success) ?? .failure(.lost) }
    }

    private func send(_ frame: Frame, within limit: Duration) async -> Result<Frame, Failure> {
        guard let service, let descriptor = try? address.connectAsAgent() else { return .failure(.notRunning) }
        guard ServiceAddress.isSameUser(descriptor) else {
            close(descriptor)
            return .failure(.notConfirmed)
        }
        let channel = Channel(descriptor: descriptor, inputLimit: AgentMessage.answerLimit)
        defer { channel.close() }
        let isLate = Flag()
        let timer = Task {
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            isLate.raise()
            channel.close()
        }
        defer { timer.cancel() }
        let answer = await withTaskCancellationHandler {
            channel.send(frame)
            return try? await channel.next()
        } onCancel: {
            channel.close()
        }
        guard let answer else { return .failure(isLate.isRaised ? .late : .lost) }
        // It was the last to use the socket, by writing this.
        guard channel.isPeer(running: service) else { return .failure(.notConfirmed) }
        return .success(answer)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var isRaised: Bool { lock.withLock { raised } }
        func raise() { lock.withLock { raised = true } }
    }
}
