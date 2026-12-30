import Foundation
import NexoProtocol

/// What an agent can do with the ones that the person connected to its terminal. The service knows which terminal that is, and
/// nothing here can name another one.
enum WireTool: String, CaseIterable {
    case connectedAgents = "connected_agents"
    case askAgent = "ask_agent"
    case readAnswer = "read_answer"
    case answerAgent = "answer_agent"

    private var title: String {
        switch self {
        case .connectedAgents: "Agentes ligados a este terminal"
        case .askAgent: "Perguntar a outro agente"
        case .readAnswer: "Buscar uma resposta"
        case .answerAgent: "Responder a outro agente"
        }
    }

    private var text: String {
        switch self {
        case .connectedAgents: Texts.connectedAgents
        case .askAgent: Texts.askAgent
        case .readAnswer: Texts.readAnswer
        case .answerAgent: Texts.answerAgent
        }
    }

    /// The name of each one, what it is and whether it has to come.
    private var fields: [(name: String, text: String, isNeeded: Bool)] {
        switch self {
        case .connectedAgents: []
        case .askAgent: [("question", Texts.askedText, true), ("to", Texts.to, false)]
        case .readAnswer: [("question_id", Texts.askedQuestion, true)]
        case .answerAgent: [("question_id", Texts.receivedQuestion, true), ("answer", Texts.answerText, true)]
        }
    }

    var description: JSONValue {
        let properties = Dictionary(uniqueKeysWithValues: fields.map { field in
            (field.name, ["type": "string", "description": .string(field.text)] as JSONValue)
        })
        return [
            "name": .string(rawValue),
            "title": .string(title),
            "description": .string(text),
            "inputSchema": [
                "type": "object", "properties": .object(properties),
                "required": .array(fields.filter(\.isNeeded).map { .string($0.name) }), "additionalProperties": false,
            ],
            // What leaves goes only to an agent that the person chose, and changes nothing by itself.
            "annotations": [
                "readOnlyHint": .bool(self == .connectedAgents || self == .readAnswer), "destructiveHint": false, "openWorldHint": false,
            ],
        ]
    }

    /// `nil` for arguments that are not of this tool. How large a text may be is up to the service, which says so.
    func request(_ arguments: JSONValue?) -> AgentRequest? {
        let given: [String: JSONValue]
        switch arguments {
        case nil, .null: given = [:]
        case .object(let fields): given = fields
        default: return nil
        }
        let known = fields
        guard given.keys.allSatisfy({ name in known.contains { $0.name == name } }) else { return nil }
        func text(_ name: String) -> String? { given[name]?.text }
        func id(_ name: String) -> UUID? { text(name).flatMap(UUID.init(exactly:)) }
        switch self {
        case .connectedAgents: return .connectedAgents
        case .askAgent:
            guard let question = text("question") else { return nil }
            // Some send an empty one, or nothing, when there is none.
            switch given["to"] {
            case nil, .null, "": return .ask(to: nil, text: question)
            default: return text("to").flatMap(AgentTag.init).map { .ask(to: $0, text: question) }
            }
        case .readAnswer: return id("question_id").map(AgentRequest.readAnswer)
        case .answerAgent:
            guard let question = id("question_id"), let answer = text("answer") else { return nil }
            return .answer(question, text: answer)
        }
    }

    func texts(_ found: Result<AgentAnswer, AgentDoorClient.Failure>) -> (texts: [String], isError: Bool) {
        // Only for this reading. Whoever answered wrote before it was made, and so cannot have it in what they wrote.
        let mark = UUID()
        return switch found {
        case .success(.agents(let agents, let groups, let questions)):
            (
                agents.isEmpty && groups.isEmpty ? [Texts.nobodyConnected]
                    : [(agents.map(Texts.connected) + groups.map(Texts.connected)).joined(separator: "\n")] + questions.map(Texts.received),
                false
            )
        case .success(.asked(let question)): (Texts.asked(question, mark), false)
        case .success(.askedAll(let questions)): (questions.flatMap { Texts.asked($0, mark) }, false)
        case .success(.noted): ([Texts.answered], false)
        // The one of the other tool is about a permission that the person gives in the window.
        case .success(.refused(.noWindow, _)): ([Texts.nobodySees], true)
        case .success(.refused(let reason, let agent)): ([Texts.refusal(reason, agent)], true)
        // Of other requests, that these never make.
        case .success(.page), .success(.nothingEarlier), .success(.woken): ([Texts.exchangeFailure(.lost)], true)
        case .failure(let failure): ([Texts.exchangeFailure(failure)], true)
        }
    }
}
