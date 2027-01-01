import Foundation
import NexoProtocol

/// What a CLI asks the person to allow. All of it is text of the CLI: it is shown letter by letter, and becomes nothing else.
struct ChatQuestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case command
        /// The name of the file.
        case change(String)
        case read
        case site(String)
        /// All of the internet, as the CLI said it.
        case internet
        case tool(String)
    }

    struct Option: Equatable, Identifiable, Sendable {
        enum Kind: Equatable, Sendable, CaseIterable {
            case refuse
            /// Ends the answer, for when the CLI has no way to refuse.
            case stop
            /// For longer than once. The title says what it covers and until when.
            case allowScope
            case allowOnce

            var allows: Bool { self == .allowOnce || self == .allowScope }
        }

        let id: String
        let kind: Kind
        /// Only of one with a scope. The others have the words of the Nexo.
        var scope = ""

        var title: String {
            switch kind {
            case .refuse: "Recusar"
            case .stop: "Parar resposta"
            case .allowOnce: "Permitir uma vez"
            case .allowScope: ChatPlainText.line(scope, limit: 60)
            }
        }
    }

    enum Answer: Equatable, Sendable { case allowedOnce, allowedScope(String), refused }
    enum Ending: Equatable, Sendable { case refused, stopped, unconfirmed }

    enum State: Equatable, Sendable {
        case waiting, sending, stopping
        case answered(Answer)
        case cancelled, expired
        /// A permission may have gone out, and nobody knows what came of it.
        case unconfirmed
        /// A question that this version does not know, and how the service ended it.
        case unknown(Ending)
    }

    enum Line: Equatable, Sendable {
        case text(String), added(String), removed(String)
    }

    let id: String
    let agent: Agent
    /// Of a subagent, when the CLI says who asks.
    var asker: String?
    let kind: Kind
    /// With everything that cannot be seen already written.
    let lines: [Line]
    /// The folder, already short.
    var place: String?
    var isOutsideProject = false
    /// The CLI did not send all of it, or it did not fit. Then it cannot be allowed.
    let isIncomplete: Bool
    let options: [Option]
    var state = State.waiting

    static let lineLimit = 2_000
    static let textLimit = 262_144

    init(
        id: String, agent: Agent, asker: String? = nil, kind: Kind, lines: [Line], place: String? = nil,
        isOutsideProject: Bool = false, isIncomplete: Bool = false, options: [Option], state: State = .waiting
    ) {
        self.id = id
        self.agent = agent
        self.asker = asker
        self.kind = kind
        self.place = place
        self.isOutsideProject = isOutsideProject
        self.state = state
        var shown: [Line] = [], room = Self.textLimit, fits = true
        for line in lines {
            guard shown.count < Self.lineLimit, line.text.utf8.count <= room else {
                fits = false
                break
            }
            room -= line.text.utf8.count
            // One line of the screen is one line of the CLI, so that a new one cannot look like something of the Nexo.
            for part in line.text.split(separator: "\n", omittingEmptySubsequences: false) {
                shown.append(line.with(ChatPlainText.exact(String(part))))
            }
        }
        if shown.count > Self.lineLimit {
            shown = Array(shown.prefix(Self.lineLimit))
            fits = false
        }
        self.lines = shown
        self.isIncomplete = isIncomplete || !fits || shown.allSatisfy { $0.text.allSatisfy(\.isWhitespace) }
        self.options = Self.answers(options, canAllow: !self.isIncomplete)
    }

    /// The ones that may be shown, in the order of the design: to refuse first, and to allow once at the end.
    private static func answers(_ options: [Option], canAllow: Bool) -> [Option] {
        var seen: Set<String> = []
        let known = options.filter { option in
            guard seen.insert(option.id).inserted, canAllow || !option.kind.allows else { return false }
            // Without what it covers, nobody knows what they would be allowing.
            return option.kind != .allowScope || !option.title.isEmpty
        }
        let canRefuse = known.contains { $0.kind == .refuse }
        return Option.Kind.allCases.flatMap { kind in
            // With a way to refuse, the button to stop is the one at the top.
            kind == .stop && canRefuse ? [] : known.filter { $0.kind == kind }
        }
    }

    var isOpen: Bool { [.waiting, .sending, .stopping].contains(state) }
    var canBeAllowed: Bool { options.contains { $0.kind.allows } }

    /// One line, for after the answer and for VoiceOver.
    var summary: String {
        switch kind {
        case .change(let file): ChatPlainText.line(file, limit: 120)
        case .site(let site): ChatPlainText.line(site, limit: 120)
        case .internet: "acesso a toda a internet"
        case .command, .read, .tool: ChatPlainText.line(lines.first { !$0.text.isEmpty }?.text ?? "", limit: 120)
        }
    }

    var title: String {
        let name = agent.displayName
        return switch kind {
        case .command: "\(name) quer rodar um comando"
        case .change(let file): "\(name) quer mudar \(ChatPlainText.line(file, limit: 80))"
        case .read: "\(name) quer ler um arquivo"
        case .site: "\(name) quer acessar um site"
        case .internet: "\(name) quer acesso a toda a internet"
        case .tool(let tool): "\(name) quer usar \(ChatPlainText.line(tool, limit: 80))"
        }
    }

    /// Beside the answers: where it would happen.
    var placeText: String? {
        if isOutsideProject { return "Fora da pasta do projeto" }
        if kind == .internet { return "Qualquer site" }
        return place.map { ChatPlainText.line($0) }
    }

    /// Below the answers, when some of them are missing.
    var note: String? {
        guard state == .waiting else { return nil }
        if !canBeAllowed { return "Para fazer esse pedido de novo, use o \(agent.displayName) no terminal." }
        return nil
    }

    /// In the place of the whole box, once there is nothing to answer. The second line is less strong.
    var ending: (text: String, subject: String?, detail: String?)? {
        switch state {
        case .waiting, .sending, .stopping: return nil
        case .answered(.allowedOnce): return ("Você permitiu uma vez: ", summary, nil)
        case .answered(.allowedScope(let scope)):
            let scope = ChatPlainText.line(scope, limit: 60)
            return scope.isEmpty ? ("Você permitiu neste chat: ", summary, nil) : ("Você escolheu “\(scope)”: ", summary, nil)
        case .answered(.refused): return ("Você recusou: ", summary, nil)
        case .cancelled: return ("A pergunta foi cancelada porque você parou a resposta.", nil, nil)
        case .expired: return ("A pergunta expirou. \(refusedText)", nil, nil)
        case .unconfirmed:
            return kind == .command
                ? ("Não deu para confirmar se o comando rodou.", nil, "Confira na pasta antes de pedir de novo.")
                : ("Não deu para confirmar se o pedido foi feito.", nil, "Confira antes de pedir de novo.")
        case .unknown(let ending):
            let detail = switch ending {
            case .refused: "Ela foi recusada. Atualize o Nexo ou use o \(agent.displayName) no terminal."
            case .stopped: "A resposta foi parada. Atualize o Nexo ou use o \(agent.displayName) no terminal."
            case .unconfirmed: "Não deu para confirmar como a pergunta foi encerrada."
            }
            return ("O \(agent.displayName) fez uma pergunta que o Nexo não conhece.", nil, detail)
        }
    }

    private var refusedText: String {
        switch kind {
        case .command: "O comando não foi permitido."
        case .change: "A mudança não foi permitida."
        case .read: "A leitura não foi permitida."
        case .site, .internet: "O acesso não foi permitido."
        case .tool: "O pedido não foi permitido."
        }
    }

    /// Told to VoiceOver when it changes to this. The command itself is read inside the box.
    var announcement: String? {
        switch state {
        case .waiting: title
        case .sending: "Enviando resposta…"
        case .stopping: "Parando…"
        case .answered: nil
        case .cancelled, .expired, .unconfirmed, .unknown:
            ending.map { [$0.text, $0.detail].compactMap(\.self).joined(separator: " ") }
        }
    }
}

extension ChatQuestion.Line {
    var text: String {
        switch self {
        case .text(let text), .added(let text), .removed(let text): text
        }
    }

    /// With the sign of a change, as it is shown.
    var shown: String {
        switch self {
        case .text(let text): text
        case .added(let text): "+ \(text)"
        case .removed(let text): "− \(text)"
        }
    }

    fileprivate func with(_ text: String) -> Self {
        switch self {
        case .text: .text(text)
        case .added: .added(text)
        case .removed: .removed(text)
        }
    }
}

/// How much of a request the person had in front of them. Nothing can be allowed before all of it was.
struct ChatQuestionReading: Equatable {
    /// More lines than these on the screen start folded.
    static let foldLimit = 6
    static let foldedLines = 4

    private(set) var isUnfolded = false
    /// From the top of the box, without a gap.
    private(set) var seen: CGFloat = 0
    /// How much of a wrap or of a pixel may be missing.
    private static let slack = CGFloat(1)

    static func isLong(_ lines: Int) -> Bool { lines > foldLimit }

    func isFolded(lines: Int) -> Bool { Self.isLong(lines) && !isUnfolded }

    mutating func unfold() {
        isUnfolded = true
        // What was seen was the folded one.
        seen = 0
    }

    /// At another width the lines are others.
    mutating func reset() { seen = 0 }

    /// `visible` is what shows of the box now, from its top, and `height` is all of it.
    mutating func show(_ visible: ClosedRange<CGFloat>?, height: CGFloat) {
        guard let visible, visible.upperBound > visible.lowerBound else { return }
        if visible.lowerBound <= seen + Self.slack { seen = min(height, max(seen, visible.upperBound)) }
    }

    /// A short one has to be on the screen now. One longer than the window was read until its end, which is still there.
    func canAllow(_ visible: ClosedRange<CGFloat>?, height: CGFloat, lines: Int) -> Bool {
        guard height > 0, !isFolded(lines: lines), let visible else { return false }
        guard visible.upperBound >= height - Self.slack else { return false }
        return visible.lowerBound <= Self.slack || Self.isLong(lines) && seen >= height - Self.slack
    }
}
