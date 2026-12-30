import Dispatch
import Foundation
import NexoProtocol

/// `nexo-mcp antigravity-hook`, which Antigravity runs as it starts a conversation and at the end of each turn. It tells the
/// service which conversation that is, and nothing else of what came.
///
/// Antigravity waits for it. Whatever goes wrong ends as if nothing had: soon, with an empty answer and not a word about it. The
/// service then does not know the conversation, and says so to who asks for it.
enum AntigravityHook {
    static let option = "antigravity-hook"
    /// From the start to the end, also with nobody on the other side.
    static let patience = Duration.milliseconds(800)
    /// The last thing that the person wrote comes too.
    static let inputLimit = 1 << 20

    private struct Event: Decodable {
        var hookEventName: String?
        var conversationId: String
        var rootConversationId: String
    }

    /// `nil` for what says nothing, and for a subagent: its conversation is inside the one of the terminal. Without the root nobody
    /// can tell which of the two it is.
    static func request(from input: Data) -> AgentRequest? {
        guard let event = try? JSONDecoder().decode(Event.self, from: input), event.conversationId == event.rootConversationId,
              let id = UUID(exactly: event.conversationId) else { return nil }
        return .conversation(id: id, hasStarted: event.hookEventName == "Stop")
    }

    /// Returns within the limit, whatever `tell` and the two sides do.
    static func run(
        input: Int32, output: Int32, within limit: Duration = patience, tell: @escaping @Sendable (AgentRequest) async -> Void
    ) {
        let end = DispatchTime.now() + .milliseconds(Int(limit / .milliseconds(1)))
        if let told = readAll(input, until: end).flatMap(request) { deliver(told, until: end, tell) }
        // It fits in any pipe, so this does not wait either.
        _ = writeAll(Data("{}\n".utf8), to: output)
    }

    /// Nothing is told past the limit, and what is still being told by then is cancelled. `wait` is only another one in the tests.
    static func deliver(
        _ told: AgentRequest, until end: DispatchTime, _ tell: @escaping @Sendable (AgentRequest) async -> Void,
        wait: (DispatchSemaphore) -> DispatchTimeoutResult? = { _ in nil }
    ) {
        guard DispatchTime.now() < end else { return }
        let isDone = DispatchSemaphore(value: 0)
        let work = Task {
            if !Task.isCancelled { await tell(told) }
            isDone.signal()
        }
        if (wait(isDone) ?? isDone.wait(timeout: end)) == .timedOut { work.cancel() }
    }

    /// Up to the end, also of what is too long: whoever is still writing would find the other side closed. Then it is `nil`, and
    /// also when the end does not come in time.
    private static func readAll(_ input: Int32, until end: DispatchTime) -> Data? {
        var data = Data(), chunk = [UInt8](repeating: 0, count: 64 << 10), isTooLong = false
        while true {
            let now = DispatchTime.now()
            guard now < end else { return nil }
            var side = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
            let ready = poll(&side, 1, Int32((end.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1))
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let count = read(input, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return count == 0 && !isTooLong ? data : nil }
            isTooLong = isTooLong || data.count + count > inputLimit
            if isTooLong { data = Data() } else { data += chunk.prefix(count) }
        }
    }
}
