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

    private let service: CodeHash?
    /// The tests put another one here, which takes too long.
    var connect: @Sendable () throws -> Int32

    /// `address` only says where to look. `service` is who has to be there, and without it nobody is.
    public init(address: ServiceAddress, service: CodeHash?) {
        self.service = service
        connect = { try address.connectAsAgent() }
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

    /// Waits for as long as it takes for a question to the agent that this runs in, and says that it got here. `nil` when there will
    /// be none: the service is not there, does not know who asks, or has another one that waits in this place.
    public func listen() async -> String? {
        guard let frame = try? AgentMessage.encode(AgentRequest.listen) else { return nil }
        guard case .success(let answer) = await exchange(frame, saying: AgentMessage.taken) else { return nil }
        guard case .woken(let text)? = AgentMessage.readAnswer(answer) else { return nil }
        return text
    }

    /// The limit is of all of it, also of what only blocks a thread: getting there, and finding out who answered.
    private func send(_ frame: Frame, within limit: Duration) async -> Result<Frame, Failure> {
        let (results, result) = AsyncStream.makeStream(of: Result<Frame, Failure>.self, bufferingPolicy: .bufferingOldest(1))
        let work = Task.detached {
            result.yield(await exchange(frame))
            result.finish()
        }
        let timer = Task.detached {
            try? await Task.sleep(for: limit)
            result.yield(.failure(.late))
            result.finish()
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        return await results.first { _ in true } ?? .failure(.lost)
    }

    /// Ends with its task. `receipt` goes back when the answer is of the service, and it is the one to close after that.
    private func exchange(_ frame: Frame, saying receipt: Frame? = nil) async -> Result<Frame, Failure> {
        guard let service, let descriptor = try? connect() else { return .failure(.notRunning) }
        guard ServiceAddress.isSameUser(descriptor) else {
            close(descriptor)
            return .failure(.notConfirmed)
        }
        let channel = Channel(descriptor: descriptor, inputLimit: AgentMessage.answerLimit)
        defer { channel.close() }
        let answer = await withTaskCancellationHandler {
            channel.send(frame)
            return try? await channel.next()
        } onCancel: {
            channel.close()
        }
        guard let answer else { return .failure(.lost) }
        // It was the last to use the socket, by writing this.
        guard channel.isPeer(running: service) else { return .failure(.notConfirmed) }
        if let receipt {
            channel.send(receipt)
            // Closing now could leave it behind.
            _ = try? await channel.next()
        }
        return .success(answer)
    }
}
