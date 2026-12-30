import Foundation
import NexoProtocol

/// The Model Context Protocol, over the lines of the standard input and output: a few tools, and nothing that this side starts.
///
/// Whatever comes in, it answers or ignores, and goes on.
public actor HelperServer {
    public typealias Ask = @Sendable (AgentRequest) async -> Result<AgentAnswer, AgentDoorClient.Failure>

    /// The ones it knows, from the newest. All of them are the same for tools that answer with text.
    static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let toolName = "previous_context"
    private static let callLimit = 30
    private static let callPeriod = Duration.seconds(60)

    private let appVersion: String
    private let ask: Ask
    private let write: @Sendable (Data) -> Void
    private var reader = LineReader()
    private var running: (id: JSONValue, number: Int, task: Task<Void, Never>)?
    private var lastNumber = 0
    /// Was cancelled, and may still be letting go of the service.
    private var leaving: Task<Void, Never>?
    private var calls: [ContinuousClock.Instant] = []
    /// The ones about other agents, by their numbers. They do not wait for each other: while one waits for an answer, the agent
    /// may be asked something.
    private var exchanges: [Int: (id: JSONValue, task: Task<Void, Never>)] = [:]
    private var exchangeCalls: [ContinuousClock.Instant] = []
    private static let exchangeLimit = 8
    private static let exchangeCallLimit = 60

    public init(appVersion: String, write: @escaping @Sendable (Data) -> Void, ask: @escaping Ask) {
        self.appVersion = appVersion
        self.write = write
        self.ask = ask
    }

    public func receive(_ bytes: Data) {
        for line in reader.read(bytes) {
            switch line {
            case .tooLong: fail(.null, -32600, "Request too long")
            case .text(let text): receive(line: text)
            }
        }
    }

    /// Until the last call ends, also a cancelled one. For the tests.
    func settle() async {
        await (running?.task ?? leaving)?.value
        for exchange in exchanges.values { await exchange.task.value }
    }

    private func receive(line: Data) {
        guard line.contains(where: { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\t") && $0 != UInt8(ascii: "\r") }) else { return }
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: line) else { return fail(.null, -32700, "Parse error") }
        guard message.isObject, message["jsonrpc"] == "2.0" else { return fail(.null, -32600, "Invalid request") }
        let id = message["id"]
        guard let method = message["method"]?.text else {
            // An answer, and nothing was asked.
            if message["result"] == nil, message["error"] == nil { fail(id.flatMap(Self.valid) ?? .null, -32600, "Invalid request") }
            return
        }
        guard let id else { return notice(method, message["params"]) }
        guard let id = Self.valid(id) else { return fail(.null, -32600, "Invalid request") }

        switch method {
        case "initialize": answer(id, greeting(message["params"]))
        case "ping": answer(id, [:])
        case "tools/list": answer(id, ["tools": .array([Self.tool] + WireTool.allCases.map(\.description))])
        case "tools/call": call(id, message["params"])
        default: fail(id, -32601, "Method not found")
        }
    }

    /// The number of a request comes back in its answer, and nobody gets to choose a large answer.
    private static func valid(_ id: JSONValue) -> JSONValue? {
        switch id {
        case .integer, .number: id
        case .string(let text) where text.utf8.count <= 256: id
        default: nil
        }
    }

    private func notice(_ method: String, _ parameters: JSONValue?) {
        guard method == "notifications/cancelled", let asked = parameters?["requestId"] else { return }
        for (number, exchange) in exchanges where exchange.id == asked {
            exchange.task.cancel()
            exchanges[number] = nil
        }
        guard let running, asked == running.id else { return }
        running.task.cancel()
        leaving = running.task
        self.running = nil
    }

    private func greeting(_ parameters: JSONValue?) -> JSONValue {
        let asked = parameters?["protocolVersion"]?.text
        return [
            "protocolVersion": .string(asked.flatMap { Self.versions.contains($0) ? $0 : nil } ?? Self.versions[0]),
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": "nexo", "title": "Nexo", "version": .string(appVersion)],
            "instructions": .string(Texts.instructions),
        ]
    }

    private static let tool: JSONValue = [
        "name": .string(toolName),
        "title": "Continuar de outro agente",
        "description": .string(Texts.tool),
        "inputSchema": [
            "type": "object",
            "properties": ["cursor": ["type": "string", "maxLength": .integer(Int64(AgentRequest.maxCursor)), "description": .string(Texts.cursor)]],
            "additionalProperties": false,
        ],
        "annotations": ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false],
    ]

    private func call(_ id: JSONValue, _ parameters: JSONValue?) {
        let name = parameters?["name"]?.text
        if let tool = name.flatMap(WireTool.init) { return call(id, tool, parameters?["arguments"]) }
        guard name == Self.toolName else { return fail(id, -32602, "Unknown tool") }
        let cursor: String?
        switch parameters?["arguments"] {
        case nil, .null: cursor = nil
        case .object(let fields) where fields.keys.allSatisfy { $0 == "cursor" }:
            switch fields["cursor"] {
            case nil, .null: cursor = nil
            // Some send an empty one when there is none.
            case .string(let text) where text.utf8.count <= AgentRequest.maxCursor: cursor = text.isEmpty ? nil : text
            default: return fail(id, -32602, "Invalid cursor")
            }
        default: return fail(id, -32602, "Invalid arguments")
        }
        guard running == nil else { return answer(id, Self.result(Texts.refusal(.alreadyAsking, nil), isError: true)) }
        let now = ContinuousClock.now
        calls.removeAll { now - $0 >= Self.callPeriod }
        guard calls.count < Self.callLimit else { return answer(id, Self.result(Texts.tooManyCalls, isError: true)) }
        calls.append(now)
        lastNumber += 1
        running = (id, lastNumber, Task { [number = lastNumber, leaving] in
            // Its connection ends first, or the service would take this one for a second request at the same time.
            await leaving?.value
            // Whoever cancelled does not expect an answer.
            guard !Task.isCancelled else { return }
            let found = await ask(.previousContext(cursor: cursor))
            // The agent chooses the ids, and may repeat one.
            if running?.number == number { running = nil }
            if !Task.isCancelled { answer(id, Self.result(found)) }
        })
    }

    private func call(_ id: JSONValue, _ tool: WireTool, _ arguments: JSONValue?) {
        guard let request = tool.request(arguments) else { return fail(id, -32602, "Invalid arguments") }
        let now = ContinuousClock.now
        exchangeCalls.removeAll { now - $0 >= Self.callPeriod }
        guard exchanges.count < Self.exchangeLimit, exchangeCalls.count < Self.exchangeCallLimit else {
            return answer(id, Self.result(Texts.tooManyCalls, isError: true))
        }
        exchangeCalls.append(now)
        lastNumber += 1
        exchanges[lastNumber] = (id, Task { [number = lastNumber] in
            let found = await ask(request)
            exchanges[number] = nil
            guard !Task.isCancelled else { return }
            let (texts, isError) = tool.texts(found)
            answer(id, Self.result(texts, isError: isError))
        })
    }

    private static func result(_ found: Result<AgentAnswer, AgentDoorClient.Failure>) -> JSONValue {
        switch found {
        case .success(.page(let text, let next, let wasCut)):
            // The notices come apart from the text, which only says what was said before.
            let notices = (wasCut ? [Texts.wasCut] : []) + (next.map { [Texts.next($0)] } ?? [])
            return result([text] + notices, isError: false)
        case .success(.nothingEarlier): return result(Texts.nothingEarlier, isError: false)
        // Of other requests, that this one never makes.
        case .success(.noted), .success(.agents), .success(.asked), .success(.askedAll), .success(.woken): return result(Texts.failure(.lost), isError: true)
        case .success(.refused(let reason, let agent)): return result(Texts.refusal(reason, agent), isError: true)
        case .failure(let failure): return result(Texts.failure(failure), isError: true)
        }
    }

    private static func result(_ text: String, isError: Bool) -> JSONValue { result([text], isError: isError) }

    private static func result(_ texts: [String], isError: Bool) -> JSONValue {
        ["content": .array(texts.map { ["type": "text", "text": .string($0)] }), "isError": .bool(isError)]
    }

    private func answer(_ id: JSONValue, _ result: JSONValue) { write((["jsonrpc": "2.0", "id": id, "result": result] as JSONValue).line) }

    private func fail(_ id: JSONValue, _ code: Int64, _ message: String) {
        write((["jsonrpc": "2.0", "id": id, "error": ["code": .integer(code), "message": .string(message)]] as JSONValue).line)
    }
}
