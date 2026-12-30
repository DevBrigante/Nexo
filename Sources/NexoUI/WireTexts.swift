import Foundation
import NexoCanvas
import NexoProtocol

/// Which way a wire goes, and between whom.
struct WireRoute: Equatable {
    var source, target: String
    /// The project, and the branch of each one when they are not in the same.
    var place: String
    var goesBothWays: Bool

    var spokenName: String { goesBothWays ? "\(source) e \(target)" : "\(source) para \(target)" }
}

/// What the person can do in the panel of a wire.
enum WireAction: Hashable {
    case toggleAsking, toggleAnsweringBack
    case connect, review, disconnect
    /// Without leaving the ones that wait.
    case disconnectAnyway
    case cancel(UUID)
    case showConversation, showCanvas
    case open(WireFile)
    case close
}

struct WireButton: Equatable {
    let title: String
    let action: WireAction
}

/// Before anything goes through the wire.
struct WireForm: Equatable {
    /// It had a permission before, or the person took it away. Nothing comes checked.
    let isAgain: Bool
    /// It is on the canvas, and stays there if the person changes their mind.
    let isOnCanvas: Bool
    /// Whether the source also gets questions.
    let canGoBothWays: Bool
    var mayAsk: Bool
    var goesBothWays = false
    /// Waiting for the service.
    var isSending = false
    /// Why these two cannot talk now. The wire stays until the person takes it away.
    var problem: String?

    var canConnect: Bool { mayAsk && !isSending && problem == nil }
}

/// One thing that happened, instead of the whole conversation.
struct WireStatus: Equatable {
    enum Sign { case warning, clock, done }

    let title: String
    let sign: Sign
    let heading: String
    let lines: [String]
    /// The question it is about.
    var question: WireQuestion?
    var primary: WireButton

    static let refused = WireStatus(
        title: "Permissão negada", sign: .warning, heading: "Conexão não autorizada",
        lines: ["O destino não aceitou a conexão.", "Nenhuma mensagem foi entregue."],
        primary: WireButton(title: "Ver permissões", action: .review)
    )

    static let agentChanged = WireStatus(
        title: "O destino mudou", sign: .warning, heading: "Outro processo nesta janela",
        lines: ["O processo atual não herdou o acesso.", "Confira o novo destinatário e suas permissões."],
        primary: WireButton(title: "Rever conexão", action: .review)
    )

    static func missing(_ file: WireFile) -> WireStatus {
        WireStatus(
            title: "Referência indisponível", sign: .warning, heading: "O arquivo citado foi movido",
            lines: ["\(WireText.name(of: file)) não está mais na pasta.", "A conversa continua disponível."],
            primary: WireButton(title: "Ver conversa", action: .showConversation)
        )
    }

    static func cancelledTooLate(_ question: WireQuestion) -> WireStatus {
        WireStatus(
            title: "Cancelamento após entrega", sign: .warning, heading: "O pedido já foi recebido",
            lines: ["O pedido saiu da fila antes do cancelamento.", "Confira a conversa antes de repetir o envio."],
            question: question, primary: WireButton(title: "Ver conversa", action: .showConversation)
        )
    }

    static func disconnectingBusy(_ question: WireQuestion) -> WireStatus {
        WireStatus(
            title: "Revogar com pedido ativo", sign: .warning, heading: "Há uma pergunta na fila",
            lines: ["Desconectar remove o pedido pendente.", "Os dois terminais continuam abertos."],
            question: question, primary: WireButton(title: "Revogar e cancelar", action: .disconnectAnyway)
        )
    }

    static let disconnected = WireStatus(
        title: "Acesso revogado", sign: .done, heading: "Sem permissão de envio",
        lines: ["O cabo anterior não aceita novas perguntas.", "Os terminais continuam independentes."],
        primary: WireButton(title: "Ver no canvas", action: .showCanvas)
    )

    /// `nil` when the conversation says it all, or when it is for an alert.
    static func of(_ question: WireQuestion, answeredBy name: String) -> WireStatus? {
        let conversation = WireButton(title: "Ver conversa", action: .showConversation)
        switch question.progress {
        case .delivered:
            return WireStatus(
                title: "Entrega confirmada", sign: .clock, heading: "Recebida pelo \(name)",
                lines: ["O destinatário recebeu a pergunta.", "A resposta ainda não chegou."],
                question: question, primary: conversation
            )
        case .answering(let text, _):
            return WireStatus(
                title: "Resposta em andamento", sign: .clock, heading: "\(name) está respondendo",
                lines: [WireText.clean(text)], question: question,
                primary: WireButton(title: "Ver pedido", action: .showConversation)
            )
        case .answered(let reply) where reply.isLate:
            return WireStatus(
                title: "Resposta após o prazo", sign: .done, heading: "Resposta recebida às \(WireText.time(reply.at))",
                lines: ["O \(name) respondeu ao pedido original.", "Nenhuma mensagem foi reenviada."],
                question: question, primary: WireButton(title: "Ler resposta", action: .showConversation)
            )
        case .unconfirmed:
            return WireStatus(
                title: "Entrega incerta", sign: .warning, heading: "Sem confirmação de entrega",
                lines: ["O destino deixou de responder.", "Confira o pedido antes de reenviar."],
                question: question, primary: WireButton(title: "Consultar pedido", action: .showConversation)
            )
        case .notDelivered(.sourceClosed):
            return WireStatus(
                title: "Origem indisponível", sign: .warning, heading: "A origem deixou de responder",
                lines: ["A pergunta não foi entregue.", "Nada foi enviado para outra janela."],
                question: question, primary: conversation
            )
        case .waiting, .answered, .unanswered, .notDelivered: return nil
        }
    }
}

/// One of the two said this.
struct WireMessage: Equatable, Identifiable {
    enum Tone { case neutral, failure }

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
    var files: [WireFile] = []

    var spokenName: String { "\(sender), \(time)" }

    static func all(
        in questions: [WireQuestion], name: (TerminalID) -> String, other: (TerminalID) -> TerminalID
    ) -> [WireMessage] {
        questions.flatMap { question in
            let answerer = name(other(question.asker)), asker = name(question.asker)
            var asked = WireMessage(
                id: ID(question: question.id, isAnswer: false), sender: asker, time: WireText.time(question.askedAt),
                text: WireText.clean(question.text)
            )
            (asked.note, asked.tone) = note(of: question.progress, asker: asker, answerer: answerer)
            asked.canCancel = question.progress == .waiting
            func answer(_ text: String, at date: Date, note: String?, files: [WireFile] = []) -> WireMessage {
                WireMessage(
                    id: ID(question: question.id, isAnswer: true), sender: answerer, time: WireText.time(date),
                    text: WireText.clean(text), note: note, files: files
                )
            }
            switch question.progress {
            case .answering(let text, let date): return [asked, answer(text, at: date, note: "Ainda respondendo.")]
            case .answered(let reply):
                let note = reply.isLate ? "Chegou depois do prazo." : nil
                return [asked, answer(reply.text, at: reply.at, note: note, files: reply.files)]
            default: return [asked]
            }
        }
    }

    private static func note(of progress: WireQuestion.Progress, asker: String, answerer: String) -> (String?, Tone) {
        switch progress {
        case .waiting: ("Esperando. O \(answerer) está ocupado.", .neutral)
        case .delivered(let date): ("Entregue às \(WireText.time(date)).", .neutral)
        case .unanswered(let date): ("Entregue às \(WireText.time(date)). Sem resposta.", .neutral)
        case .answering, .answered: (nil, .neutral)
        case .unconfirmed: ("Sem confirmação de entrega.", .failure)
        case .notDelivered(.cancelled): ("Não entregue. Você cancelou.", .neutral)
        case .notDelivered(.targetClosed): ("Não entregue. O \(answerer) está encerrado.", .failure)
        case .notDelivered(.sourceClosed): ("Não entregue. O \(asker) deixou de responder.", .failure)
        case .notDelivered(.otherConversation): ("Não entregue. O \(answerer) mudou de conversa.", .failure)
        case .notDelivered(.tooMany): ("Não entregue. Foram muitas mensagens seguidas sem você.", .failure)
        }
    }
}

enum WireText {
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

    static func number(of question: WireQuestion) -> String {
        let zeros = String(repeating: "0", count: max(0, 3 - "\(question.number)".count))
        return "Pedido  \(zeros)\(question.number)  ·  \(time(question.askedAt))"
    }

    static func waited(since start: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return "Aguardando há " + (seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min")
    }

    static func name(of file: WireFile) -> String { CleanName.withoutControls(file.name) }

    static func reference(to file: WireFile) -> String {
        name(of: file) + (file.line.map { "   ·   linha \($0)" } ?? "")
    }

    /// The branch, or the folder outside Git.
    static func place(project: String, of source: TerminalState, and target: TerminalState, home: String) -> String {
        func spot(_ state: TerminalState) -> String {
            let branch = CleanName.clean(state.branch ?? "")
            return branch.isEmpty ? ProgramList.name(ofFolder: state.folder, home: home) : branch
        }
        let from = spot(source), to = spot(target)
        return "\(CleanName.clean(project)) / \(from == to ? from : "\(from) → \(to)")"
    }
}

extension DialogContent {
    private static func aboutWire(_ title: String, _ text: String, _ secondary: String, _ primary: Button) -> DialogContent {
        DialogContent(
            layout: .occupied, title: title, text: text, secondary: secondary,
            buttons: [Button(title: "Voltar", width: Metrics.Dialog.locateBackWidth), primary]
        )
    }

    private static let showOnCanvas = Button(title: "Ver no canvas", style: .primary, width: Metrics.Dialog.locateWidth)

    static func wireCancelled(answerer: String) -> DialogContent {
        aboutWire(
            "Pedido cancelado", "A pergunta não foi entregue ao \(answerer).",
            "Você pode perguntar de novo pelo terminal.", showOnCanvas
        )
    }

    static func wireUnanswered(answerer: String) -> DialogContent {
        aboutWire(
            "Sem resposta do \(answerer)", "O pedido foi entregue há 30 minutos.",
            "O agente ainda pode responder. Confira o terminal antes de repetir a pergunta.", showOnCanvas
        )
    }

    static func wireTargetClosed(answerer: String) -> DialogContent {
        aboutWire(
            "\(answerer) está encerrado", "A pergunta não foi entregue.",
            "Confira o destinatário antes de enviar a pergunta novamente.", showOnCanvas
        )
    }

    static func disconnecting(_ route: WireRoute) -> DialogContent {
        aboutWire(
            "Desconectar os agentes?", "\(route.source) \(route.goesBothWays ? "↔" : "→") \(route.target)",
            "Novas perguntas ficam bloqueadas. Os dois terminais continuam abertos.",
            Button(title: "Desconectar", style: .destructive, width: Metrics.Dialog.locateWidth)
        )
    }
}

extension WireRefusal {
    /// For a wire that is on the canvas. `target` is the agent in the terminal it goes to.
    func problem(target: Agent?) -> String {
        switch self {
        case .doesNotAnswer: "O \(target?.displayName ?? "agente") não recebe perguntas pelo cabo."
        case .notLinked: "Este Codex não está ligado ao Nexo."
        case .plainShell, .sameTerminal, .otherProject, .alreadyConnected: "Falta um agente em um destes terminais."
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
        case .plainShell: .wireWithoutAgent
        case .otherProject: nil
        }
    }
}
