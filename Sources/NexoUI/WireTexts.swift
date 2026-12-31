import Foundation
import NexoCanvas
import NexoProtocol

/// What one side of a wire is called.
struct WireName: Equatable, Sendable {
    /// Alone, or at the start of a line.
    let alone: String
    /// After an article, as in "o Codex" and "ao Codex".
    let named: String

    init(_ name: String) { (alone, named) = (name, name) }

    init(alone: String, named: String) { (self.alone, self.named) = (alone, named) }
}

/// Which way a wire goes, and between whom.
struct WireRoute: Equatable, Sendable {
    /// The agent of each side, or its shell.
    var source, target: String
    var project: String
    /// The branch of each side, or its folder outside Git. `nil` while the terminals are not there.
    var sourcePlace: String?, targetPlace: String?
    var goesBothWays: Bool

    private var hasOnePlace: Bool { sourcePlace == targetPlace }
    /// Then the branch says which one is which.
    private var isSameAgent: Bool { source == target }

    var place: String {
        guard let sourcePlace, let targetPlace else { return project }
        return "\(project) / \(hasOnePlace ? sourcePlace : "\(sourcePlace) → \(targetPlace)")"
    }

    /// Said only by the agents.
    var withoutPlaces: WireRoute {
        var route = self
        (route.sourcePlace, route.targetPlace) = (nil, nil)
        return route
    }

    /// From the other side.
    var reversed: WireRoute {
        WireRoute(
            source: target, target: source, project: project, sourcePlace: targetPlace, targetPlace: sourcePlace,
            goesBothWays: goesBothWays
        )
    }

    var spokenName: String { goesBothWays ? both : "\(source) para \(targetName.named)" }

    var sourceName: WireName { WireName(source) }
    var targetName: WireName {
        guard isSameAgent else { return WireName(target) }
        if !hasOnePlace, let targetPlace { return WireName("\(target) de \(targetPlace)") }
        return WireName(alone: "O outro \(target)", named: "outro \(target)")
    }

    /// The two of them, as in "entre Claude Code e Codex".
    var both: String { isSameAgent ? "os dois \(source)" : "\(source) e \(target)" }

    // MARK: What the person allows

    /// The whole name is in the tip of `place`.
    private func short(_ branch: String) -> String { truncateMiddle(branch, to: Metrics.WirePanel.branchLetters) }

    var sourceAsks: String {
        guard isSameAgent else { return "\(source) pode perguntar, e o \(target) responde." }
        guard !hasOnePlace, let sourcePlace, let targetPlace else { return "\(source) pode perguntar, e o outro responde." }
        return "\(source) de \(short(sourcePlace)) pode perguntar, e o de \(short(targetPlace)) responde."
    }

    var targetAsks: String {
        guard isSameAgent else { return "\(target) também pode perguntar" }
        guard !hasOnePlace, let targetPlace else { return "O outro também pode perguntar" }
        return "O de \(short(targetPlace)) também pode perguntar"
    }

    // MARK: What the person does next

    var ready: String {
        goesBothWays ? "Conectados. Peça a um dos agentes para falar com o outro."
            : "Conectados. Peça ao \(source) para falar com o \(targetName.named)."
    }

    var firstQuestion: String {
        goesBothWays ? "Peça a um dos agentes, no terminal dele, para falar com o outro."
            : "Peça ao \(source), no terminal dele, para falar com o \(targetName.named)."
    }

    var apart: String { isSameAgent ? "Os dois \(source) foram desconectados." : "\(both) foram desconectados." }

    var paused: String { "\(WireText.maxRow) mensagens sem você. O cabo entre \(both) está em pausa." }
}

/// What the person can do in the panel of a wire.
enum WireAction: Hashable {
    case toggleAnsweringBack
    case connect
    /// From a conversation that is over. It goes back to the form, and allows nothing by itself.
    case connectAgain
    case disconnect
    case cancel(UUID)
    /// After a pause.
    case goOn
    case close
}

struct WireButton: Equatable {
    let title: String
    let action: WireAction
}

/// Why the two terminals of a wire cannot be connected now. The wire stays until the person takes it away.
struct WireObstacle: Equatable {
    let title: String
    var note: String?
}

/// Before anything goes through the wire. To connect is to allow it.
struct WireForm: Equatable {
    /// Why it has to be confirmed again.
    var reason: String?
    /// It is on the canvas, and stays there if the person changes their mind.
    let isOnCanvas: Bool
    /// Whether the source also gets questions.
    let canGoBothWays: Bool
    var goesBothWays = false
    /// Waiting for the service.
    var isSending = false
    var obstacle: WireObstacle?
    /// How the last try ended.
    var error: String?

    var canConnect: Bool { !isSending && obstacle == nil }
}

/// What went through the wire, and what the person can do about it.
struct WireConversation: Equatable {
    enum Access: Equatable {
        case open, paused
        /// Without permission.
        case over(canConnect: Bool)
    }

    var messages: [WireMessage]
    var access: Access
}

/// One of the two said this.
struct WireMessage: Equatable, Identifiable {
    enum Tone { case neutral, warning, failure }

    struct ID: Hashable {
        let question: UUID
        let isAnswer: Bool
    }

    let id: ID
    let sender, time, text: String
    /// What came of it.
    var note: String?
    var tone = Tone.neutral
    /// It is still waiting.
    var canCancel = false

    var spokenName: String { "\(sender), \(time)" }

    /// Each answer right below its question. `goneAnyway` are the ones that went before the person could cancel them.
    static func all(in state: WireState, route: WireRoute, goneAnyway: Set<UUID> = []) -> [WireMessage] {
        state.questions.flatMap { question in
            let isFromSource = question.from == state.wire.first.terminal
            let asker = isFromSource ? route.sourceName : route.targetName
            let answerer = isFromSource ? route.targetName : route.sourceName
            var asked = WireMessage(
                id: ID(question: question.id, isAnswer: false), sender: asker.alone, time: WireText.time(question.askedAt),
                text: WireText.clean(question.text)
            )
            if case .over(let left) = state.access, question.mayStillChange {
                let who = left.map { $0 == question.from ? asker : answerer }
                asked.note = WireText.over(question, left: who)
                asked.tone = .failure
            } else if question.state == .delivered, goneAnyway.contains(question.id) {
                asked.note = "Entregue às \(WireText.delivery(of: question)), antes do cancelamento."
                asked.tone = .warning
            } else {
                let agent = (isFromSource ? state.wire.second : state.wire.first).agent
                (asked.note, asked.tone) = WireText.outcome(
                    of: question.state, sentAt: question.deliveredAt ?? question.askedAt, asker: asker, answerer: answerer, agent,
                    paused: "O cabo"
                )
                if case .waiting = question.state { asked.canCancel = true }
            }
            guard case .answered(let text, let date, let isLate) = question.state else { return [asked] }
            return [asked, WireMessage(
                id: ID(question: question.id, isAnswer: true), sender: answerer.alone, time: WireText.time(date),
                text: WireText.clean(text),
                // With the wire, the service forgot the answer too.
                note: isLate && state.isAllowed ? "Chegou depois de 30 minutos. Peça ao \(asker.named) para ler a resposta." : nil
            )]
        }
    }
}

private extension AgentQuestion {
    /// While the wire is there, something else may come of it.
    var mayStillChange: Bool {
        switch state {
        case .waiting, .delivered, .unanswered(.timedOut), .unanswered(.turnEnded): true
        case .unanswered, .answered, .notDelivered: false
        }
    }
}

enum WireText {
    /// How many messages go by without the person before the pause. The service counts them.
    static let maxRow = 10

    static let reopened = "A conexão foi interrompida. Confirme de novo."
    static let agentChanged = "Um dos agentes mudou. Confirme de novo."
    static let tooMany = "O limite é de 32 cabos ligados, somando todos os projetos. Desconecte um para ligar outro."
    static let paused = "Em pausa, depois de \(maxRow) mensagens sem você."
    static let howToGoOn = "Envie algo em um dos terminais ou continue por aqui."
    static let company = "As mensagens vão para a empresa do outro agente, inclusive uma senha colada na conversa."

    static func refused(by name: WireName) -> String { "O \(name.named) não aceitou a conexão. Nada foi enviado." }

    // MARK: What came of a question

    fileprivate static func delivery(of question: AgentQuestion) -> String { time(question.deliveredAt ?? question.askedAt) }

    /// `agent` is the one that would answer, and `paused` is what is in pause when the question waits for that.
    static func outcome(
        of state: AgentQuestion.State, sentAt: Date, asker: WireName, answerer: WireName, _ agent: Agent, paused: String
    ) -> (String?, WireMessage.Tone) {
        let sent = "Entregue às \(time(sentAt))."
        return switch state {
        case .waiting(.busy): ("Esperando. O \(answerer.named) está ocupado.", .neutral)
        case .waiting(.notListening): ("Esperando. \(whenItListens(answerer, agent))", .neutral)
        case .waiting(.paused): ("Esperando. \(paused) está em pausa.", .neutral)
        case .waiting(.openElsewhere):
            (
                "Esperando. A conversa do \(answerer.named) também está aberta em outro terminal. Feche uma delas para ele receber.",
                .neutral
            )
        case .delivered: ("\(sent) Esperando a resposta.", .neutral)
        case .answered: (nil, .neutral)
        case .unanswered(.timedOut): ("\(sent) Sem resposta em 30 minutos. Ela ainda pode chegar.", .neutral)
        case .unanswered(.turnEnded): ("\(sent) O \(answerer.named) parou sem responder. A resposta ainda pode chegar.", .neutral)
        case .unanswered(.conversationChanged): ("\(sent) O \(answerer.named) mudou de conversa sem responder.", .neutral)
        case .unanswered(.notConfirmed):
            ("Não deu para confirmar a entrega. Confira no terminal do \(answerer.named).", .failure)
        case .unanswered(.cut): ("\(sent) Sem resposta.", .neutral)
        case .notDelivered(.canceled): ("Não entregue. Você cancelou.", .neutral)
        case .notDelivered(.askerGaveUp): ("Não entregue. O \(asker.named) desistiu da pergunta.", .neutral)
        case .notDelivered(.timedOut): ("Não entregue. A pergunta esperou 30 minutos na fila.", .failure)
        case .notDelivered(.conversationChanged): ("Não entregue. Um dos agentes mudou de conversa.", .failure)
        case .notDelivered(.notAllowed): ("Não entregue. O \(asker.named) não tem mais permissão para perguntar.", .failure)
        case .notDelivered(.refused): ("Não entregue. O \(answerer.named) recusou a pergunta. Confira se ele está atualizado.", .failure)
        // Only of a group.
        case .notDelivered(.receiverGone): ("Não entregue. O \(answerer.named) foi fechado antes da entrega.", .failure)
        case .notDelivered(.askerGone): ("Não entregue. O \(asker.named) foi fechado antes da entrega.", .failure)
        case .notDelivered(.groupOver): ("Não entregue. O grupo foi desfeito antes da entrega.", .failure)
        case .notDelivered(.wouldGoAround):
            ("Não entregue. O \(answerer.named) já espera uma resposta que depende do \(asker.named).", .failure)
        case .notDelivered(.queueFull): ("Não entregue. O \(answerer.named) já tem muitas perguntas na fila.", .failure)
        }
    }

    /// It only hears of a question at the end of a turn, and there was none since it opened, or the person stopped it.
    private static func whenItListens(_ name: WireName, _ agent: Agent) -> String {
        agent == .codex
            ? "O \(name.named) ainda não tem uma conversa. Envie algo no terminal dele para começar."
            : "Envie algo no terminal do \(name.named). Com o auxiliar do Nexo, ele recebe a pergunta ao terminar de responder."
    }

    /// Of one that had no answer when the wire ended. `left` is who is not there anymore, when it is known.
    fileprivate static func over(_ question: AgentQuestion, left: WireName?) -> String {
        let isDelivered = if case .waiting = question.state { false } else { true }
        let reason = left.map { "O \($0.named) foi fechado antes da \(isDelivered ? "resposta" : "entrega")." }
            ?? "Um dos agentes mudou ou foi fechado\(isDelivered ? " antes da resposta" : "")."
        return (isDelivered ? "Entregue às \(delivery(of: question)). " : "Não entregue. ") + reason
    }

    /// In the question about a terminal that is about to close, with who is at the other end of each of its wires. `nil` when
    /// nothing was said in them.
    static func closing(_ wires: [(other: WireName, state: WireState?)]) -> String? {
        let conversations = wires.compactMap(\.state).filter { !$0.questions.isEmpty }
        guard let wire = wires.first, let state = conversations.first else { return nil }
        guard wires.count == 1 else {
            let lost = conversations.count == 1 ? "a conversa é apagada" : "as conversas são apagadas"
            return "Os \(wires.count) cabos deste terminal saem, e \(lost)."
        }
        return switch state.waiting {
        case 0: "O cabo com o \(wire.other.named) sai, e a conversa entre eles é apagada."
        case 1: "O cabo com o \(wire.other.named) sai. A pergunta que está esperando é cancelada, e a conversa é apagada."
        case let waiting:
            "O cabo com o \(wire.other.named) sai. As \(waiting) perguntas que estão esperando são canceladas, e a conversa é apagada."
        }
    }

    // MARK: Pieces

    /// Written by an agent, which may put anything in it. The lines stay.
    static func clean(_ text: String) -> String {
        text.replacing("\r\n", with: "\n").replacing("\t", with: "    ")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { CleanName.withoutControls(String($0)) }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func time(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: Locale(identifier: "pt_BR")))
    }

    /// The branch, or the folder outside Git.
    static func place(of state: TerminalState, home: String) -> String {
        let branch = CleanName.clean(state.branch ?? "")
        return branch.isEmpty ? ProgramList.name(ofFolder: state.folder, home: home) : branch
    }
}

private extension WireState {
    /// How many questions go no further when the wire leaves.
    var waiting: Int { isAllowed ? questions.count { if case .waiting = $0.state { true } else { false } } : 0 }
}

extension DialogContent {
    /// Everything that was said goes with the wire.
    static func disconnecting(_ route: WireRoute, _ state: WireState) -> DialogContent {
        let waiting = state.waiting
        let askers = state.isAllowed ? Set(state.questions.filter { $0.state == .delivered }.map(\.from)) : []
        let conversation = "a conversa entre \(route.both) é apagada."
        let lost: String = switch waiting {
        case 0: "A" + conversation.dropFirst()
        case 1: "A pergunta que está esperando é cancelada, e \(conversation)"
        default: "As \(waiting) perguntas que estão esperando são canceladas, e \(conversation)"
        }
        let unanswered: String? = askers.count > 1 ? "Os dois ficam sem as respostas que estão esperando." : askers.first.map {
            let name = $0 == state.wire.first.terminal ? route.sourceName : route.targetName
            return "O \(name.named) não vai receber a resposta que está esperando."
        }
        return DialogContent(
            title: "Desconectar os terminais?", text: "Os dois terminais continuam abertos, com o que estiver rodando.",
            secondary: lost, note: unanswered,
            buttons: [
                Button(title: "Voltar", width: Metrics.Dialog.alertBackWidth),
                Button(title: "Desconectar", style: .destructive, width: Metrics.WirePanel.questionWidth),
            ]
        )
    }
}

extension WireRefusal {
    /// For a wire that is on the canvas. `target` is the agent in the terminal it goes to.
    func obstacle(target: Agent?) -> WireObstacle {
        switch self {
        case .doesNotAnswer: WireObstacle(title: "O \(target?.displayName ?? "agente") não recebe perguntas pelo cabo.")
        case .notLinked: WireObstacle(title: "Este Codex não está ligado ao Nexo.")
        case .plainShell, .sameTerminal, .otherProject, .alreadyConnected:
            WireObstacle(
                title: "Abra um agente em cada terminal",
                note: "Um cabo liga dois agentes. Quem recebe a pergunta precisa ser o Claude Code ou o Codex."
            )
        }
    }

    /// What the person hears of it. `target` is the agent they went for. `nil` when the canvas offers no way to it.
    func notice(source: Agent?, target: Agent?) -> CanvasNotice? {
        switch self {
        case .sameTerminal: .wireToItself
        case .alreadyConnected(let wire):
            source.flatMap { source in target.map { .wireExists(wire, source, $0) } }
        case .doesNotAnswer: target.map(CanvasNotice.wireDoesNotAnswer)
        case .notLinked: .wireNotLinked
        case .plainShell: [source, target].compactMap(\.self).first { !$0.connects }.map(CanvasNotice.wireNotForAgent) ?? .wireWithoutAgent
        case .otherProject: nil
        }
    }
}
