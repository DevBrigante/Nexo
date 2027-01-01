import Foundation
import NexoProtocol

/// What is in the field and was not sent.
struct ChatComposerState: Equatable, Sendable {
    /// Without the mentions, which stand between its letters.
    var text = ""
    /// In the order of the text.
    var mentions: [ChatMentionChip] = []
    var attachments: [ChatAttachedFile] = []

    /// The same ones as the chat has.
    static let textLimit = 1_048_576
    static let mentionLimit = 32
    static let attachmentLimit = 32

    /// Esc stops the agent only now. An empty line that was typed is something that the person wrote.
    var isEmpty: Bool { text.isEmpty && mentions.isEmpty && attachments.isEmpty }

    /// Spaces and lines alone say nothing to an agent.
    var hasContent: Bool {
        !attachments.isEmpty || !mentions.isEmpty || text.contains { !$0.isWhitespace }
    }

    var block: ChatSendBlock? {
        if let problem = mentions.lazy.compactMap(\.problem).first { return .mention(problem) }
        if attachments.count > Self.attachmentLimit { return .tooManyAttachments(attachments.count - Self.attachmentLimit) }
        if mentions.count > Self.mentionLimit { return .tooManyMentions(mentions.count - Self.mentionLimit) }
        if text.utf8.count > Self.textLimit { return .textTooLong }
        return hasContent ? nil : .empty
    }

    /// A message that came back from the conversation, after what was already being written. Nothing is lost, even past the
    /// limits: `block` then says what is too much.
    mutating func takeBack(_ message: ChatPersonMessage) {
        let hadText = !text.isEmpty || !mentions.isEmpty
        if hadText { text += text.hasSuffix("\n\n") ? "" : text.hasSuffix("\n") ? "\n" : "\n\n" }
        let start = text.utf16.count
        text += message.text
        mentions += message.mentions.map { mention in
            var mention = mention
            mention.offset += start
            // Whoever sends it looks at it again.
            mention.problem = nil
            return mention
        }
        let known = Set(attachments.map(\.id))
        attachments += message.attachments.filter { !known.contains($0.id) }
    }
}

enum ChatSendBlock: Equatable, Sendable {
    case answering, menuOpen, compacting, empty, textTooLong
    case tooManyAttachments(Int), tooManyMentions(Int)
    case mention(ChatMentionChip.Problem)
    case unavailable(String)

    /// In the field, above the text. Nothing for what the person sees by themselves.
    var message: String? {
        switch self {
        case .answering, .menuOpen, .compacting, .empty: nil
        case .textTooLong: "A mensagem passou de 1 MB. Tire uma parte para enviar."
        case .tooManyAttachments(let extra):
            "Cabem \(ChatComposerState.attachmentLimit) anexos. Tire \(ChatTexts.count(extra, "anexo", "anexos")) para enviar."
        case .tooManyMentions(let extra):
            "Cabem \(ChatComposerState.mentionLimit) menções. Tire \(ChatTexts.count(extra, "menção", "menções")) para enviar."
        case .mention(let problem): problem.message
        case .unavailable(let reason): reason
        }
    }

    /// For VoiceOver, on the button.
    var help: String? {
        switch self {
        case .answering: "Espere a resposta terminar ou pare o agente"
        case .menuOpen: "Feche o menu aberto para enviar"
        case .compacting: "Espere a mensagem anterior sair"
        case .empty: "Escreva uma mensagem para enviar"
        default: message
        }
    }
}

struct ChatAttachedFile: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable, CaseIterable { case image, pdf, code, video, audio, model, other }

    let id: String
    var name: String
    var kind: Kind
    var bytes: Int?
}

/// A chat or a file inside a text. It is where the letter `offset` of the text would be, in UTF-16.
struct ChatMentionChip: Equatable, Sendable {
    enum Target: Hashable, Sendable {
        case chat(String)
        /// Inside the project.
        case file(String)
        case folder(String)
    }

    enum Problem: Equatable, Sendable {
        case missingFile, missingFolder, deletedChat
        case unreachable(String)

        var message: String {
            switch self {
            case .missingFile: "Esse arquivo não existe mais. Tire a menção para enviar."
            case .missingFolder: "Essa pasta não existe mais. Tire a menção para enviar."
            case .deletedChat: "Esse chat foi apagado. Tire a menção para enviar."
            case .unreachable(let reason): reason
            }
        }
    }

    var target: Target
    var name: String
    /// The project of a chat, or the folder of a file.
    var place = ""
    /// Of a chat.
    var agent: Agent?
    var offset: Int
    var problem: Problem?

    /// For VoiceOver.
    var spoken: String {
        let kind = switch target {
        case .chat: "Menção"
        case .file: "Arquivo"
        case .folder: "Pasta"
        }
        let parts = [kind, ChatPlainText.mentionName(name), ChatPlainText.line(place), problem?.message ?? ""]
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// The text of the field as AppKit has it, where each mention is one character.
enum ChatFieldText {
    /// The one of AppKit for something that is not a letter.
    static let mark: Character = "\u{FFFC}"

    /// With a mark in the place of each mention. What is out of place goes to the closest one, so that no mention is lost.
    /// `places` are where the marks ended up, in order. A mark that the text already had is dropped.
    static func joined(_ text: String, _ mentions: [ChatMentionChip]) -> (field: String, places: [Int]) {
        let letters = Array(text.utf16), markUnits = Array(String(mark).utf16)
        var result: [UInt16] = [], places: [Int] = [], start = 0
        func add(upTo end: Int) {
            guard end > start else { return }
            result += letters[start..<end].filter { !markUnits.contains($0) }
            start = end
        }
        for mention in mentions.sorted(by: { $0.offset < $1.offset }) {
            add(upTo: whole(mention.offset, in: letters))
            places.append(result.count)
            result += markUnits
        }
        add(upTo: letters.count)
        return (String(decoding: result, as: UTF16.self), places)
    }

    /// The other way. `places` are the ones of the mentions in `field`, in order. A mark that is not one of them is dropped.
    static func split(_ field: String, places: [Int]) -> (text: String, offsets: [Int]) {
        let known = Set(places)
        let markUnit = String(mark).utf16.first
        var letters: [UInt16] = [], offsets: [Int] = []
        for (index, unit) in field.utf16.enumerated() {
            if unit != markUnit { letters.append(unit) } else if known.contains(index) { offsets.append(letters.count) }
        }
        return (String(decoding: letters, as: UTF16.self), offsets)
    }

    /// What comes from outside. It cannot bring a mention, nor what would be drawn as nothing.
    static func clean(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return String(String.UnicodeScalarView(lines.unicodeScalars.filter { scalar in
            if scalar == "\n" || scalar == "\t" { return true }
            return scalar != "\u{FFFC}" && scalar.properties.generalCategory != .control
        }))
    }

    /// The same for a text with mentions, which stay between the same letters.
    static func clean(_ text: String, _ mentions: [ChatMentionChip]) -> (text: String, mentions: [ChatMentionChip]) {
        let letters = Array(text.utf16)
        var result = "", start = 0
        let moved = mentions.sorted { $0.offset < $1.offset }.map { chip in
            let place = max(start, whole(chip.offset, in: letters))
            result += clean(String(decoding: letters[start..<place], as: UTF16.self))
            start = place
            var mention = chip
            mention.offset = result.utf16.count
            return mention
        }
        result += clean(String(decoding: letters[start...], as: UTF16.self))
        return (result, moved)
    }

    /// Not between the two halves of a letter.
    private static func whole(_ offset: Int, in letters: [UInt16]) -> Int {
        let place = min(max(0, offset), letters.count)
        guard place > 0, place < letters.count, UTF16.isTrailSurrogate(letters[place]), UTF16.isLeadSurrogate(letters[place - 1])
        else { return place }
        return place - 1
    }
}
