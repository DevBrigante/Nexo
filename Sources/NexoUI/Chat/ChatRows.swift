import Foundation

/// A piece of the conversation as the list has it. A long answer is several of them, so that only what shows is measured
/// and drawn, however much an agent wrote.
struct ChatRow: Equatable, Identifiable, Sendable {
    enum Content: Equatable, Sendable {
        case text(String)
        case code(ChatCode)
        case thinking(String)
        /// Everything else is one row.
        case item(ChatItem.Body)
    }

    struct ID: Hashable, Sendable {
        let item: String
        let part: Int
    }

    let id: ID
    let content: Content
    /// The one above is part of the same text, and there is no gap between them.
    var isContinuation = false
}

struct ChatCode: Equatable, Sendable {
    /// What the agent wrote after the fence, as `swift`.
    let language: String
    let text: String
    /// The ones that are not shown. Copying takes all of them.
    let hiddenLines: Int
    /// What is shown.
    let shown: String
}

enum ChatRows {
    /// Of a row of text. Close to two screens, which is quick to measure.
    static let textLimit = 4_000
    static let codeLines = 120
    static let codeLimit = 16_000
    /// Of an item, against an agent that never ends one. What is past it is said to be missing.
    static let itemLimit = 2_097_152
    /// Of what the person sent, which is one bubble.
    static let bubbleLimit = 6_000

    static func make(_ item: ChatItem) -> [ChatRow] {
        switch item.body {
        case .agent(let text): return rows(of: text, in: item.id, isThinking: false)
        case .thinking(let text): return rows(of: text, in: item.id, isThinking: true)
        case .person(let message):
            let first = ChatRow(id: .init(item: item.id, part: 0), content: .item(item.body))
            guard let notice = ChatTexts.delivery(message.delivery) else { return [first] }
            return [first, ChatRow(id: .init(item: item.id, part: 1), content: .item(.notice(notice)))]
        default: return [ChatRow(id: .init(item: item.id, part: 0), content: .item(item.body))]
        }
    }

    private static func rows(of text: String, in item: String, isThinking: Bool) -> [ChatRow] {
        let isCut = text.utf8.count > itemLimit
        let whole = isCut ? String(decoding: text.utf8.prefix(itemLimit), as: UTF8.self) : text
        var contents: [(ChatRow.Content, Bool)] = []
        for block in isThinking ? [.text(ChatPlainText.message(whole))] : ChatBlocks.split(whole) {
            switch block {
            case .text(let text):
                for (index, piece) in pieces(text).enumerated() {
                    contents.append((isThinking ? .thinking(piece) : .text(piece), index > 0))
                }
            case .code(let language, let text): contents.append((.code(code(language, text)), false))
            }
        }
        if isCut { contents.append((.text("O resto desta resposta é longo demais para mostrar aqui."), false)) }
        return contents.enumerated().map { index, content in
            ChatRow(id: .init(item: item, part: index), content: content.0, isContinuation: content.1)
        }
    }

    private static func code(_ language: String, _ text: String) -> ChatCode {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var count = 0, length = 0
        for line in lines {
            guard count < codeLines, length + line.utf8.count <= codeLimit else { break }
            count += 1
            length += line.utf8.count + 1
        }
        // One line alone may be longer than all that fits.
        guard count > 0 else {
            let start = String((lines.first ?? "").prefix(codeLimit / 4)) + "…"
            return ChatCode(language: language, text: text, hiddenLines: max(0, lines.count - 1), shown: start)
        }
        let shown = lines.prefix(count).joined(separator: "\n")
        return ChatCode(language: language, text: text, hiddenLines: lines.count - count, shown: shown)
    }

    /// Cut at the end of a line, or of a word, or anywhere when there is none in the second half. Together they are the text.
    static func pieces(_ text: String) -> [String] {
        var pieces: [String] = [], rest = text[...]
        while rest.utf8.count > textLimit {
            let start = rest[..<cut(rest)]
            let half = rest.utf8.index(rest.startIndex, offsetBy: textLimit / 2)
            if let line = start.lastIndex(of: "\n"), line >= half {
                // What ends here is the space between the two rows.
                pieces.append(String(rest[..<line]))
                rest = rest[rest.index(after: line)...]
            } else {
                let end = start.lastIndex(of: " ").flatMap { $0 >= half ? rest.index(after: $0) : nil } ?? start.endIndex
                pieces.append(String(rest[..<end]))
                rest = rest[end...]
            }
        }
        if !rest.isEmpty || pieces.isEmpty { pieces.append(String(rest)) }
        return pieces
    }

    /// The last whole letter that fits. One letter may have any number of marks over it, and then it is cut.
    private static func cut(_ text: Substring) -> String.Index {
        var index = text.utf8.index(text.startIndex, offsetBy: textLimit)
        while UTF8.isContinuation(text.utf8[index]) { index = text.utf8.index(before: index) }
        var letter = index
        for _ in 0..<64 where letter > text.startIndex {
            if text.startsLetter(at: letter) { return letter }
            letter = text.unicodeScalars.index(before: letter)
        }
        return index
    }

    /// What fits in the bubble of a message of the person, and whether that is all.
    static func bubble(_ message: ChatPersonMessage) -> (text: String, mentions: [ChatMentionChip], isCut: Bool) {
        guard message.text.utf8.count > bubbleLimit else { return (message.text, message.mentions, false) }
        let shown = String(pieces(String(decoding: message.text.utf8.prefix(bubbleLimit), as: UTF8.self))[0])
        let end = shown.utf16.count
        return (shown + "…", message.mentions.filter { $0.offset <= end }, true)
    }
}

/// An answer in the two shapes that it is shown in: text, and code between fences. The rest of what an agent writes to give
/// shape to a text stays as it wrote it. A link is only letters, and an image is its address.
enum ChatBlocks {
    enum Block: Equatable { case text(String), code(language: String, String) }

    static func split(_ text: String) -> [Block] {
        let clean = ChatPlainText.message(text)
        guard clean.contains("```") || clean.contains("~~~") else { return paragraph(clean[...]) }
        var blocks: [Block] = []
        var writing: [Substring] = [], code: [Substring] = []
        var fence: (mark: Character, length: Int, language: String)?
        for line in clean.split(separator: "\n", omittingEmptySubsequences: false) {
            if let open = fence {
                if let end = Self.fence(line), end.mark == open.mark, end.length >= open.length, end.language.isEmpty {
                    blocks.append(.code(language: open.language, code.joined(separator: "\n")))
                    code = []
                    fence = nil
                } else {
                    code.append(line)
                }
            } else if let start = Self.fence(line) {
                blocks += paragraph(writing.joined(separator: "\n")[...])
                writing = []
                fence = start
            } else {
                writing.append(line)
            }
        }
        // While the answer arrives, the end of the code did not come yet.
        if let fence { blocks.append(.code(language: fence.language, code.joined(separator: "\n"))) }
        return blocks + paragraph(writing.joined(separator: "\n")[...])
    }

    private static func fence(_ line: Substring) -> (mark: Character, length: Int, language: String)? {
        let start = line.drop { $0 == " " }
        guard line.count - start.count < 4, let mark = start.first, mark == "`" || mark == "~" else { return nil }
        let rest = start.drop { $0 == mark }
        let length = start.count - rest.count
        guard length >= 3, !rest.contains("`") else { return nil }
        return (mark, length, ChatPlainText.line(String(rest), limit: 40))
    }

    private static func paragraph(_ text: Substring) -> [Block] {
        let trimmed = text.trimmingCharacters(in: .newlines)
        return trimmed.isEmpty ? [] : [.text(trimmed)]
    }
}

private extension Substring {
    /// Whether a letter starts at this place.
    func startsLetter(at index: Index) -> Bool { String.Index(index, within: base) != nil }
}
