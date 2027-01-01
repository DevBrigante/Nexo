import Foundation
import NexoProtocol

/// How full a chat is, for the ring of the field and for what it opens. It only exists with a measure of the CLI.
struct ChatContextState: Equatable, Sendable {
    enum Level: Equatable, Sendable { case normal, warning, full }

    var agent: Agent
    /// In tokens, as the next two.
    var used: Int
    var total: Int
    /// Where the CLI compacts by itself, when it says so.
    var threshold: Int?
    /// False when the person chose to keep everything.
    var compactsByItself = true
    /// The CLI takes the request.
    var canCompact = false
    var isCompacting = false
    /// An answer is going on, and a compaction would have to wait for it.
    var isBusy = false

    /// Of 1, of the window of the model.
    var use: Double { Self.share(used, of: total) }
    /// Where the mark is, of 1. None where nothing happens by itself.
    var mark: Double? { limit == total ? nil : Self.share(limit, of: total) }
    var level: Level {
        let share = Self.share(used, of: limit) * 100
        return share >= Self.fullPercent ? .full : share >= Self.warningPercent ? .warning : .normal
    }

    private static let warningPercent: Double = 80, fullPercent: Double = 90

    /// Of what is left until something happens.
    private var limit: Int {
        guard compactsByItself, let threshold, threshold > 0, threshold < total else { return total }
        return threshold
    }

    private static func share(_ part: Int, of whole: Int) -> Double {
        whole > 0 ? min(1, max(0, Double(part) / Double(whole))) : 0
    }

    // MARK: Words

    static let title = "Contexto"
    static let compact = "Compactar"
    static let compacting = "Compactando"
    static let compactingNote = "Pode levar alguns minutos. Você já pode escrever."

    var percent: String { "\(Int((use * 100).rounded()))% usado" }
    var amount: String { "\(ChatTexts.tokens(used)) de \(ChatTexts.tokens(total))" }

    /// What happens when it fills up, which says the same as the colour.
    var explanation: String {
        let name = agent.chatName
        guard compactsByItself else { return "Compactar sozinho está desligado. Se encher, este chat para até você compactar." }
        guard mark != nil else {
            let when = agent == .antigravity ? "perto do limite" : "quando precisa"
            return "\(level == .normal ? "" : "Perto de encher. ")O \(name) compacta sozinho \(when)."
        }
        return switch level {
        case .normal: "O \(name) compacta sozinho perto de \(ChatTexts.tokens(limit))."
        case .warning: "Perto de compactar. O \(name) faz isso sozinho em \(ChatTexts.tokens(limit))."
        case .full: "Vai compactar em breve. O \(name) faz isso sozinho em \(ChatTexts.tokens(limit))."
        }
    }

    /// For VoiceOver, on the ring.
    var spoken: String {
        let end = isCompacting ? "\(Self.compacting)." : mark == nil ? "" : "Compacta sozinho perto de \(ChatTexts.tokens(limit))."
        return ["\(Self.title), \(percent), \(amount).", end].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// What a compaction left in the conversation, or what it is doing now.
enum ChatCompactionLine: Equatable, Sendable {
    case running
    case done(before: Int?, after: Int?)
    case failed(canRetry: Bool)
    case unconfirmed

    var text: String {
        switch self {
        case .running: "Compactando contexto…"
        case .done(let before?, let after?): "Contexto compactado · \(ChatTexts.tokens(before)) → \(ChatTexts.tokens(after))"
        case .done: "Contexto compactado"
        case .failed: "Não deu para compactar. Nada mudou na conversa."
        case .unconfirmed: "Não deu para confirmar se compactou."
        }
    }

    /// The arrow is not read well.
    var spoken: String {
        guard case .done(let before?, let after?) = self else { return text }
        return "Contexto compactado, de \(ChatTexts.tokens(before)) para \(ChatTexts.tokens(after))"
    }
}

extension Agent {
    /// In the middle of a text about a chat.
    var chatName: String { self == .claudeCode ? "Claude" : displayName }
}

extension ChatTexts {
    static let waitsForCompaction = "Vai ser enviada quando terminar de compactar."
    static let cancel = "Cancelar"

    /// `980`, `123 mil`, `1 milhão`, `1,2 milhão`.
    static func tokens(_ count: Int) -> String {
        let count = max(0, count)
        if count < 1000 { return "\(count)" }
        let thousands = Int((Double(count) / 1000).rounded())
        if thousands < 1000 { return "\(thousands) mil" }
        let tenths = Int((Double(count) / 100_000).rounded()), whole = tenths / 10
        let text = tenths % 10 == 0 ? "\(whole)" : "\(whole),\(tenths % 10)"
        return "\(text) \(whole < 2 ? "milhão" : "milhões")"
    }
}
