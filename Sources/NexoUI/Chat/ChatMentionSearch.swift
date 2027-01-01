import Foundation
import NexoProtocol

/// What is being written after an `@`.
struct ChatMentionQuery: Equatable, Sendable {
    /// Of the `@`, in UTF-16.
    let start: Int
    /// After it, up to the cursor.
    let text: String

    static let limit = 120

    var hasSpace: Bool { text.contains { $0.isWhitespace } }
    /// A `/` is only in the path of a file.
    var isOnlyForFiles: Bool { text.contains("/") }
    /// All of it, with the `@`.
    var range: NSRange { NSRange(location: start, length: text.utf16.count + 1) }

    /// The one that ends at the cursor. An `@` in the middle of a word, as in an e-mail, is not one.
    static func find(in field: String, caret: Int) -> ChatMentionQuery? {
        let letters = field.utf16
        guard caret > 0, let end = letters.index(letters.startIndex, offsetBy: caret, limitedBy: letters.endIndex)
        else { return nil }
        let at = UInt16(UInt8(ascii: "@")), mark = ChatFieldText.mark.utf16.first
        var index = end, length = 0
        while index > letters.startIndex, length <= limit {
            index = letters.index(before: index)
            let letter = letters[index]
            if letter == at {
                guard startsWord(index, in: field) else { return nil }
                let text = String(decoding: letters[letters.index(after: index)..<end], as: UTF16.self)
                return ChatMentionQuery(start: caret - length - 1, text: text)
            }
            if letter == mark || letter == 0x0A || letter == 0x0D { return nil }
            length += 1
        }
        return nil
    }

    private static func startsWord(_ index: String.Index, in field: String) -> Bool {
        guard index > field.startIndex else { return true }
        let before = field[field.index(before: index)]
        return before.isWhitespace || before == ChatFieldText.mark || "([{\"“‘'«—–,;:".contains(before)
    }

    /// Where a name has what was written, for it to stand out. Capital letters and accents do not matter.
    func match(in name: String) -> NSRange? {
        let part = text.split(separator: "/").last.map(String.init) ?? text
        guard !part.isEmpty, let range = name.range(of: part, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        return NSRange(range, in: name)
    }
}

struct ChatMentionCandidate: Equatable, Sendable {
    enum Status: Equatable, Sendable { case waitsForPerson, working, done, failed, quiet }

    var target: ChatMentionChip.Target
    var name: String
    /// The project of a chat, with the branch or the date when there are two alike, or the folder of a file.
    var place = ""
    var agent: Agent?
    /// Another chat made it.
    var isChild = false
    var status = Status.quiet
    /// `Sua vez`, `12 min`, `ontem`.
    var statusText = ""

    func mention(at offset: Int) -> ChatMentionChip {
        ChatMentionChip(target: target, name: name, place: place, agent: agent, offset: offset)
    }

    /// For VoiceOver, with its place in the list.
    func spoken(at index: Int, of count: Int) -> String {
        let kind = switch target {
        case .chat: ""
        case .file: "Arquivo"
        case .folder: "Pasta"
        }
        let parts = [kind, ChatPlainText.mentionName(name), ChatPlainText.line(place), statusText, "\(index + 1) de \(count)"]
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// What a search found, the best ones first.
struct ChatMentionResults: Equatable, Sendable {
    /// The text it was for.
    var query: String
    var chats: [ChatMentionCandidate] = []
    var files: [ChatMentionCandidate] = []
    /// The files take longer than the chats.
    var isLookingForFiles = false
    /// The search did not go through all of them.
    var isPartial = false
    /// Where the conversations go, when the chat runs in another place.
    var destination: String?

    static let rowLimit = 8

    /// The ones with room in the list: three chats and five files, or more of one when there are few of the other.
    var shown: (chats: [ChatMentionCandidate], files: [ChatMentionCandidate]) {
        if query.isEmpty { return (Array(chats.prefix(3)), Array(files.prefix(3))) }
        if query.contains("/") { return ([], Array(files.prefix(Self.rowLimit))) }
        // While the files are on their way, their rows wait for them, or the chats would jump.
        let fileRows = max(files.count, isLookingForFiles ? 5 : 0)
        let chatRoom = max(3, Self.rowLimit - fileRows)
        let someChats = chats.prefix(chatRoom)
        return (Array(someChats), Array(files.prefix(Self.rowLimit - someChats.count)))
    }

    var isEmpty: Bool { chats.isEmpty && files.isEmpty && !isLookingForFiles }
}

/// The list of an open `@`: when it comes, when it goes, and which row the keys are on.
struct ChatMentionSession: Equatable {
    private(set) var query: ChatMentionQuery?
    /// The marked one. It stays when the files arrive.
    private(set) var marked: ChatMentionChip.Target?
    private(set) var results: ChatMentionResults?
    private var closed: Closed?

    private struct Closed: Equatable {
        let query: ChatMentionQuery
        /// The person went on writing, and what comes next is not a search.
        let isOver: Bool
    }

    var isOpen: Bool { query != nil }
    /// Of this text. The ones of the letters before it say nothing about it.
    var current: ChatMentionResults? { results?.query == query?.text ? results : nil }

    var rows: [ChatMentionCandidate] {
        guard let current else { return [] }
        let shown = current.shown
        return shown.chats + shown.files
    }

    var markedRow: ChatMentionCandidate? { rows.first { $0.target == marked } }

    /// `isTyping` is false when only the cursor moved, which opens nothing.
    mutating func update(field: String, caret: Int, isTyping: Bool) {
        guard let found = ChatMentionQuery.find(in: field, caret: caret) else {
            end()
            // The `@` may be gone, and another one would be in its place.
            if isTyping { closed = nil }
            return
        }
        if found == query { return }
        if let closed, closed.query.start == found.start {
            let stays = closed.isOver ? found.text.hasPrefix(closed.query.text) : found.text == closed.query.text
            if stays { return end() }
        }
        guard let query, query.start == found.start else {
            guard isTyping, !found.hasSpace else { return end() }
            closed = nil
            return start(found)
        }
        // A space after a search that found nothing: it was not a name.
        if found.hasSpace, found.text.count > query.text.count, found.text.last?.isWhitespace == true, current?.isEmpty == true {
            closed = Closed(query: found, isOver: true)
            return end()
        }
        start(found)
    }

    private mutating func start(_ query: ChatMentionQuery) {
        self.query = query
        if marked != nil, markedRow == nil { marked = rows.first?.target }
    }

    mutating func show(_ results: ChatMentionResults?) {
        self.results = results
        if markedRow == nil { marked = rows.first?.target }
    }

    /// With Esc, or a click outside. It does not come back for the same text.
    mutating func dismiss() {
        if let query { closed = Closed(query: query, isOver: false) }
        end()
    }

    private mutating func end() {
        query = nil
        marked = nil
        results = nil
    }

    mutating func mark(_ target: ChatMentionChip.Target) { if rows.contains(where: { $0.target == target }) { marked = target } }

    /// It goes around.
    mutating func move(_ step: Int) {
        let rows = rows
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.target == marked } ?? (step > 0 ? -1 : 0)
        marked = rows[(index + step + rows.count) % rows.count].target
    }

    /// Below the rows: what the agent gets, or what the search could not do.
    var footer: (text: String, isWarning: Bool)? {
        guard let current else { return nil }
        if current.isPartial { return ("A busca não viu todos os arquivos.", true) }
        switch markedRow?.target {
        case .chat:
            if let place = current.destination {
                return ("A conversa inteira vai para \(ChatPlainText.line(place, limit: 60)).", false)
            }
            return ("O agente vai poder ler a conversa inteira.", false)
        case .file: return ("O agente recebe o caminho e pode ler o arquivo.", false)
        case .folder: return ("O agente recebe o caminho e pode ler a pasta.", false)
        case nil: return nil
        }
    }
}
