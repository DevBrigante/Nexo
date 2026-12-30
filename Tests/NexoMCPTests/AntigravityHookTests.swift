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

    /// What was told by the time it came back and what came out, with `input` written and then the end of it, unless it never ends.
    private func run(
        _ input: Data, ends: Bool = true, within limit: Duration = .seconds(50),
        tell: @escaping @Sendable (AgentRequest) async -> Void = { _ in }
    ) async throws -> (told: [AgentRequest], output: String, hasTakenAll: Bool) {
        var entry: [Int32] = [0, 0], exit: [Int32] = [0, 0]
        try #require(pipe(&entry) == 0 && pipe(&exit) == 0)
        // A side that closes too soon is an error of the writing, and not the end of the tests.
        signal(SIGPIPE, SIG_IGN)
        let told = Mutex<[AgentRequest]>([]), hasWritten = DispatchSemaphore(value: 0), hasTakenAll = Mutex(false)
        Thread.detachNewThread { [side = entry[1]] in
            let isTaken = writeAll(input, to: side)
            hasTakenAll.withLock { $0 = isTaken }
            if ends { close(side) }
            hasWritten.signal()
        }
        let atReturn = await withCheckedContinuation { done in
            Thread.detachNewThread { [side = entry[0], out = exit[1]] in
                AntigravityHook.run(input: side, output: out, within: limit) { request in
                    told.withLock { $0.append(request) }
                    await tell(request)
                }
                let atReturn = told.withLock { $0 }
                close(side)
                hasWritten.wait()
                done.resume(returning: atReturn)
            }
        }
        close(exit[1])
        if !ends { close(entry[1]) }
        let output = try FileHandle(fileDescriptor: exit[0], closeOnDealloc: true).readToEnd() ?? Data()
        return (atReturn, String(decoding: output, as: UTF8.self), hasTakenAll.withLock { $0 })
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
        // It ends because it is given up. On a busy computer the time may be over before it starts, and then it has more of it.
        var slow = silent
        for limit in [Duration.milliseconds(300), .seconds(2), .seconds(10)] where slow.told.isEmpty {
            slow = try await run(event(), within: limit) { _ in try? await Task.sleep(for: .seconds(3600)) }
            #expect(slow.output == "{}\n")
        }
        #expect(slow.told.count == 1)
    }

    @Test func `nothing is told after the time is over, and what was being told then is given up`() async throws {
        let request = try #require(AntigravityHook.request(from: event()))
        let isTold = await withCheckedContinuation { done in
            Thread.detachNewThread {
                let isTold = Mutex(false)
                AntigravityHook.deliver(request, until: .now(), { _ in isTold.withLock { $0 = true } }, wait: { told in
                    told.wait()
                    return .success
                })
                done.resume(returning: isTold.withLock { $0 })
            }
        }
        #expect(!isTold)
        let isGivenUp = await withCheckedContinuation { done in
            Thread.detachNewThread {
                let hasStarted = DispatchSemaphore(value: 0)
                AntigravityHook.deliver(request, until: .distantFuture, { _ in
                    hasStarted.signal()
                    try? await Task.sleep(for: .seconds(3600))
                    done.resume(returning: Task.isCancelled)
                }, wait: { _ in
                    hasStarted.wait()
                    return .timedOut
                })
            }
        }
        #expect(isGivenUp)
    }

    @Test func `what is written goes out whole, also in parts and after a signal`() {
        var taken: [Int] = [-1, 1, -1, 2], written = Data()
        let isWhole = writeAll(Data("{}\n".utf8), to: 1) { _, bytes, count in
            let part = taken.isEmpty ? count : taken.removeFirst()
            guard part > 0, let bytes else {
                errno = EINTR
                return -1
            }
            written.append(Data(bytes: bytes, count: part))
            return part
        }
        #expect(isWhole && taken.isEmpty && written == Data("{}\n".utf8))
        for answer in [0, -1] {
            var calls = 0
            let isWhole = writeAll(Data("{}\n".utf8), to: 1) { _, _, _ in
                calls += 1
                errno = EPIPE
                return answer
            }
            #expect(!isWhole && calls == 1)
        }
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
