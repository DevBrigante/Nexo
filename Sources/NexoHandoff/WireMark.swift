import Foundation

/// How a question that came through a wire or a group looks in the conversation of who got it: whose it is in the first line, and where it ends
/// by its id. `nexo-service` writes it, and the readers of the conversations find it again.
///
/// Anyone can write the same. So the text alone never says whose the words are: each reader also needs something that whoever only
/// pastes a text cannot give.
public enum WireMark {
    /// `place` is for a person to read.
    public static func heading(_ agentName: String, _ place: String) -> String {
        "\(start)\(agentName)\(middle)" + (place.isEmpty ? "" : " (\(place))")
    }

    public static func shown(_ id: UUID) -> String { id.uuidString.lowercased() }
    public static func beginning(of id: UUID) -> String { "Pergunta \(shown(id)):\n" }
    public static func end(of id: UUID) -> String { "Fim da pergunta \(shown(id))." }

    private static let start = "Pergunta do "
    private static let middle = " pelo Nexo"
    /// The ones that may ask.
    private static let agents = ["Claude Code", "Codex", "Antigravity"]

    struct Found: Equatable {
        let agentName: String
        let id: UUID
        /// `nil` when only its number went.
        let question: String?
    }

    /// The whole of a message, as it goes to Codex. With anything before or after it, it is not one.
    static func message(_ text: String) -> Found? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let (name, rest) = afterHeading(text[...]), rest.hasPrefix(":\n"), text.hasSuffix("]"),
              // What was asked may have the same words in it.
              let last = rest.range(of: "\n\n[Fim da pergunta ", options: .backwards), let id = id(rest[last.upperBound...]),
              rest[last.upperBound...].hasPrefix(shown(id) + ".") else { return nil }
        return Found(agentName: name, id: id, question: String(rest[..<last.lowerBound].dropFirst(2)))
    }

    /// Inside what Claude Code writes around the words of a hook.
    static func reminder(in text: String) -> Found? {
        guard let first = text.range(of: start), let (name, rest) = afterHeading(text[first.lowerBound...]), rest.hasPrefix(".\n") else { return nil }
        if let mark = rest.range(of: "\n\nPergunta "), let id = id(rest[mark.upperBound...]) {
            let begin = "\n\n" + beginning(of: id)
            guard rest[mark.lowerBound...].hasPrefix(begin), let last = rest.range(of: "\n" + end(of: id), options: .backwards) else { return nil }
            let from = rest.index(mark.lowerBound, offsetBy: begin.count)
            return from <= last.lowerBound ? Found(agentName: name, id: id, question: String(rest[from..<last.lowerBound])) : nil
        }
        // The name of a group comes before it, and may have the same words.
        guard let mark = rest.range(of: "pelo número ", options: .backwards), let id = id(rest[mark.upperBound...]) else { return nil }
        return Found(agentName: name, id: id, question: nil)
    }

    private static func afterHeading(_ text: Substring) -> (String, Substring)? {
        guard text.hasPrefix(start) else { return nil }
        let rest = text.dropFirst(start.count)
        guard let name = agents.first(where: { rest.hasPrefix($0 + middle) }) else { return nil }
        let after = rest.dropFirst(name.count + middle.count)
        guard after.hasPrefix(" (") else { return (name, after) }
        // A folder may have the same signs in its name.
        guard let line = after.firstIndex(of: "\n"), let close = after[..<line].lastIndex(of: ")") else { return nil }
        return (name, after[after.index(after: close)...])
    }

    private static func id(_ text: Substring) -> UUID? { UUID(uuidString: String(text.prefix(36))) }
}
