import Foundation
@testable import NexoMCP
import NexoProtocol
import Synchronization
import Testing

/// Everything that goes in and out of the helper, with a service that answers what the test says.
private final class Exchange: Sendable {
    typealias Answer = Result<AgentAnswer, AgentDoorClient.Failure>

    private let output = Mutex(Data())
    private let asked = Mutex<[AgentRequest]>([])
    private let answer: Answer?

    /// Without an answer, the service never gives one.
    init(_ answer: Answer? = .success(.nothingEarlier)) { self.answer = answer }

    var requests: [AgentRequest] { asked.withLock { $0 } }
    /// Each one in a line of its own, as the protocol asks.
    var answers: [JSONValue] {
        get throws {
            let output = output.withLock { $0 }
            #expect(output.isEmpty || output.last == UInt8(ascii: "\n"))
            return try output.split(separator: UInt8(ascii: "\n")).map { try JSONDecoder().decode(JSONValue.self, from: $0) }
        }
    }

    func server() -> HelperServer {
        HelperServer(appVersion: "1.2", write: { line in self.output.withLock { $0 += line } }, ask: { request in
            self.asked.withLock { $0.append(request) }
            if let answer = self.answer { return answer }
            try? await Task.sleep(for: .seconds(3600))
            return .failure(.lost)
        })
    }
}

private func call(_ id: Int, _ arguments: String = "{}") -> String {
    #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"previous_context","arguments":\#(arguments)}}"#
}

private extension HelperServer {
    func say(_ lines: String...) { receive(Data((lines.joined(separator: "\n") + "\n").utf8)) }
}

@Suite(.timeLimit(.minutes(1))) struct HelperServerTests {
    /// The texts of the answer to one call, and whether it is an error.
    private func result(_ answer: Exchange.Answer, _ arguments: String = "{}") async throws -> (texts: [String], isError: Bool) {
        let exchange = Exchange(answer), server = exchange.server()
        await server.say(call(1, arguments))
        await server.settle()
        let result = try #require(try exchange.answers.first?["result"])
        guard case .array(let parts)? = result["content"] else { throw CocoaError(.coderInvalidValue) }
        return (parts.compactMap { $0["text"]?.text }, result["isError"] == true)
    }

    @Test func `it starts as the protocol asks, and has a single tool`() async throws {
        let exchange = Exchange(), server = exchange.server()
        await server.say(
            #"{"jsonrpc":"2.0","id":"a","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"x","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#,
            #"{"jsonrpc":"2.0","id":4,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#
        )
        let answers = try exchange.answers
        #expect(answers.map { $0["id"] } == ["a", 2, 3, 4])
        #expect(answers[0]["result"]?["protocolVersion"] == "2025-03-26")
        #expect(answers[0]["result"]?["serverInfo"]?["version"] == "1.2")
        #expect(answers[0]["result"]?["instructions"]?.text?.contains("previous_context") == true)
        #expect(answers[1]["result"] == [:])
        guard case .array(let tools)? = answers[2]["result"]?["tools"] else { throw CocoaError(.coderInvalidValue) }
        #expect(tools.count == 1 && tools[0]["name"] == "previous_context")
        #expect(tools[0]["inputSchema"]?["additionalProperties"] == false)
        #expect(answers[3]["result"]?["protocolVersion"] == .string(HelperServer.versions[0]))
        #expect(exchange.requests.isEmpty)
    }

    @Test func `the text comes alone, and what is about it comes apart`() async throws {
        let page = AgentAnswer.page(text: "um\ndois", next: "p2", wasCut: true)
        let found = try await result(.success(page))
        #expect(found.texts == ["um\ndois", Texts.wasCut, Texts.next("p2")] && !found.isError)
        #expect(try await result(.success(.page(text: "x", next: nil, wasCut: false))).texts == ["x"])
        #expect(try await result(.success(.nothingEarlier)).texts == [Texts.nothingEarlier])
    }

    @Test func `every refusal is an error that says what to do, without a code`() async throws {
        var texts: Set<String> = []
        for reason in AgentRefusal.allCases {
            let found = try await result(.success(.refused(reason, agent: .claudeCode)))
            let text = try #require(found.texts.first)
            #expect(found.isError && found.texts.count == 1 && !text.contains(reason.rawValue))
            texts.insert(text)
        }
        #expect(texts.count == AgentRefusal.allCases.count)
        #expect(texts.contains { $0.contains("Claude Code") })
        for failure in [AgentDoorClient.Failure.notRunning, .notConfirmed, .late, .lost] {
            #expect(try await result(.failure(failure)).isError)
        }
    }

    @Test func `the cursor goes along, and nothing else does`() async throws {
        for (arguments, cursor) in [("{}", nil), ("null", nil), (#"{"cursor":null}"#, nil), (#"{"cursor":""}"#, nil), (#"{"cursor":"p2"}"#, "p2")]
            as [(String, String?)] {
            let exchange = Exchange(), server = exchange.server()
            await server.say(call(1, arguments))
            await server.settle()
            #expect(exchange.requests == [.previousContext(cursor: cursor)])
        }
        let exchange = Exchange(), server = exchange.server()
        let long = String(repeating: "a", count: AgentRequest.maxCursor + 1)
        await server.say(
            call(1, #"{"cursor":1}"#), call(2, #"{"terminal":"x"}"#), call(3, "[]"), call(4, #"{"cursor":"\#(long)"}"#),
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"other"}}"#,
            #"{"jsonrpc":"2.0","id":6,"method":"tools/call"}"#
        )
        #expect(try exchange.answers.map { $0["error"]?["code"] } == Array(repeating: -32602, count: 6))
        #expect(exchange.requests.isEmpty)
    }

    @Test func `noise is answered or ignored, and the next request still works`() async throws {
        let exchange = Exchange(), server = exchange.server()
        await server.say(
            "{", "", "  \r", "[]", #"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#, #"{"id":1,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":7,"method":"resources/list"}"#, #"{"jsonrpc":"2.0","method":"something"}"#,
            #"{"jsonrpc":"2.0","id":9,"result":{}}"#, #"{"jsonrpc":"2.0","id":{},"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":"\#(String(repeating: "a", count: 300))","method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":8}"#
        )
        await server.receive(Data([0xFF, 0xFE, 0x0A]))
        // Never kept in memory, however large.
        for _ in 0..<40 { await server.receive(Data(repeating: UInt8(ascii: "a"), count: 64 << 10)) }
        await server.receive(Data("\n".utf8))
        await server.say(#"{"jsonrpc":"2.0","id":10,"method":"ping"}"#)
        let answers = try exchange.answers
        #expect(answers.map { $0["error"]?["code"] } == [
            -32700, -32600, -32600, -32600, -32601, -32600, -32600, -32600, -32700, -32600, nil,
        ])
        #expect(answers.last == ["jsonrpc": "2.0", "id": 10, "result": [:]])
    }

    @Test func `one call at a time, and a cancelled one gets no answer`() async throws {
        let exchange = Exchange(nil), server = exchange.server()
        await server.say(call(1), call(2), #"{"jsonrpc":"2.0","id":3,"method":"ping"}"#)
        let answers = try exchange.answers
        #expect(answers.map { $0["id"] } == [2, 3])
        #expect(answers[0]["result"]?["isError"] == true)
        // Of another request.
        await server.say(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}"#)
        await server.say(call(4))
        #expect(try exchange.answers.last?["id"] == 4)
        await server.say(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)
        await server.settle()
        #expect(try exchange.answers.count == 3)
    }

    @Test func `too many calls stay here`() async throws {
        let exchange = Exchange(), server = exchange.server()
        for number in 0..<40 {
            await server.say(call(number))
            await server.settle()
        }
        #expect(exchange.requests.count == 30)
        #expect(try exchange.answers.count == 40)
    }

    /// The one that checks the assembled app expects these two, word for word.
    @Test func `the script of the protection knows the texts`() throws {
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "scripts/check-protection.sh")
        let text = try String(contentsOf: script, encoding: .utf8)
        for expected in [Texts.refusal(.unrecognized, nil), Texts.failure(.notRunning)] {
            #expect(text.contains("$(answer \"\(expected)\")"))
        }
    }

    @Test func `lines come in any pieces`() {
        var reader = LineReader()
        #expect(reader.read(Data("ab".utf8)).isEmpty)
        #expect(reader.read(Data("c\n\nd".utf8)) == [.text(Data("abc".utf8)), .text(Data())])
        #expect(reader.read(Data("\n".utf8)) == [.text(Data("d".utf8))])
        let limit = Data(repeating: 1, count: LineReader.limit), end = Data("\n".utf8)
        #expect(reader.read(limit + end) == [.text(limit)])
        #expect(reader.read(limit + [1]) == [] && reader.read(Data("tail\nok\n".utf8)) == [.tooLong, .text(Data("ok".utf8))])
    }
}
