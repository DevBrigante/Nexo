import Foundation
@testable import NexoMCP
import NexoProtocol
import Synchronization
import Testing

private let id = "11111111-2222-3333-4444-555555555555", another = "99999999-2222-3333-4444-555555555555"

/// What Antigravity writes, as its documentation shows it.
private func event(_ name: String = "Stop", _ conversation: String = id, root: String? = id, said: String = "olá") -> Data {
    let root = root.map { #""rootConversationId":"\#($0)","# } ?? ""
    return Data("""
    {"executionNum":0,"terminationReason":"NO_TOOL_CALL","fullyIdle":true,"hookEventName":"\(name)","cwd":"/a",\(root)
     "conversationId":"\(conversation)","workspacePaths":["/a"],"transcriptPath":"/etc/passwd","lastUserInput":"\(said)"}
    """.utf8)
}

@Suite(.timeLimit(.minutes(1))) struct AntigravityHookTests {
    @Test func `only the conversation of the terminal is told, and nothing else of what came`() throws {
        let known = try #require(UUID(uuidString: id))
        #expect(AntigravityHook.request(from: event()) == .conversation(id: known, hasStarted: true))
        #expect(AntigravityHook.request(from: event("SessionStart")) == .conversation(id: known, hasStarted: false))
        // Of a subagent, or of one that may be.
        #expect(AntigravityHook.request(from: event(root: another)) == nil && AntigravityHook.request(from: event(root: nil)) == nil)
        for bad in ["", "one", "../\(id)", "\(id)/..", "../../../../../../../../../../etc/x"] {
            #expect(AntigravityHook.request(from: event("Stop", bad, root: bad)) == nil)
        }
        for broken in ["", "{", "[]", "null", "{}", #"{"conversationId":7,"rootConversationId":7}"#, String(repeating: "[", count: 100_000)] {
            #expect(AntigravityHook.request(from: Data(broken.utf8)) == nil)
        }
        #expect(AntigravityHook.request(from: event().dropLast(4)) == nil)
    }

    /// What was told and what came out, with `input` written and then the end of it, unless it never ends.
    private func run(
        _ input: Data, ends: Bool = true, within limit: Duration = .seconds(50),
        tell: @escaping @Sendable (AgentRequest) async -> Void = { _ in }
    ) async throws -> (told: [AgentRequest], output: String, hasTakenAll: Bool) {
        var entry: [Int32] = [0, 0], exit: [Int32] = [0, 0]
        try #require(pipe(&entry) == 0 && pipe(&exit) == 0)
        let told = Mutex<[AgentRequest]>([]), hasWritten = DispatchSemaphore(value: 0), hasTakenAll = Mutex(false)
        Thread.detachNewThread { [side = entry[1]] in
            let count = input.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = write(side, bytes.baseAddress! + sent, bytes.count - sent)
                    guard count > 0 else { break }
                    sent += count
                }
                return sent
            }
            hasTakenAll.withLock { $0 = count == input.count }
            if ends { close(side) }
            hasWritten.signal()
        }
        await withCheckedContinuation { done in
            Thread.detachNewThread { [side = entry[0], out = exit[1]] in
                AntigravityHook.run(input: side, output: out, within: limit) { request in
                    told.withLock { $0.append(request) }
                    await tell(request)
                }
                hasWritten.wait()
                done.resume()
            }
        }
        close(exit[1])
        let output = try FileHandle(fileDescriptor: exit[0], closeOnDealloc: true).readToEnd() ?? Data()
        if !ends { close(entry[1]) }
        return (told.withLock { $0 }, String(decoding: output, as: UTF8.self), hasTakenAll.withLock { $0 })
    }

    @Test func `the answer is empty whatever comes`() async throws {
        let known = try #require(UUID(uuidString: id))
        let good = try await run(event())
        #expect(good.told == [.conversation(id: known, hasStarted: true)] && good.output == "{}\n")
        // A long text of the person is still one.
        let long = try await run(event(said: String(repeating: "a", count: 900 << 10)))
        #expect(long.told.count == 1 && long.output == "{}\n")
        // Much more than what fits in the pipe after the limit.
        let huge = event(said: String(repeating: "a", count: 3 * AntigravityHook.inputLimit))
        for bad in [Data(), Data("{".utf8), event(root: another), huge] {
            let result = try await run(bad)
            // Whoever wrote it never finds the other side closed.
            #expect(result.told.isEmpty && result.output == "{}\n" && result.hasTakenAll)
        }
    }

    @Test func `neither an input without end nor a service that does not answer holds it`() async throws {
        #expect(AntigravityHook.patience < .seconds(1))
        let silent = try await run(event(), ends: false, within: .milliseconds(50))
        #expect(silent.told.isEmpty && silent.output == "{}\n")
        let slow = try await run(event(), within: .milliseconds(300)) { _ in try? await Task.sleep(for: .seconds(3600)) }
        #expect(slow.output == "{}\n")
    }

    @Test func `the tool does not take it for an answer of its own`() async throws {
        let output = Mutex(Data())
        let server = HelperServer(appVersion: "1", write: { line in output.withLock { $0 += line } }, ask: { _ in .success(.noted) })
        await server.receive(Data((#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"previous_context"}}"# + "\n").utf8))
        await server.settle()
        let answer = try JSONDecoder().decode(JSONValue.self, from: output.withLock { $0 })
        #expect(answer["result"]?["isError"] == true)
    }
}
