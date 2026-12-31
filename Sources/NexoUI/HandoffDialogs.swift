import NexoProtocol

extension Agent {
    /// Who receives what is sent to it.
    fileprivate var company: String {
        switch self {
        case .claudeCode: "a Anthropic"
        case .codex: "a OpenAI"
        case .antigravity: "o Google"
        // It works with many, and Nexo never sends it anything.
        case .openCode: "o serviço que o OpenCode usa"
        }
    }

    /// It does not always write down that a stretch of the conversation was undone.
    fileprivate var mayKeepUndone: Bool { self != .codex }

    /// "do Claude Code, do Codex e do Antigravity", with `word` before each name.
    static func list(_ agents: [Agent], _ word: String) -> String {
        let names = agents.map { "\(word) \($0.displayName)" }
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " e " + last
    }
}

extension HandoffRefusal {
    var text: String {
        let owners = from.isEmpty ? "" : " " + Agent.list(from, "do")
        return switch reason {
        case .unknown: "Não deu para saber qual conversa é deste terminal. Nada foi enviado."
        case .toResume: "Nada foi enviado. Reabra \(Agent.list(from, "o")) aqui, retome a conversa e peça de novo."
        case .unreadable: "Não deu para ler a conversa\(owners). Nada foi enviado."
        case .shared: "A conversa\(owners) ficou aberta em dois terminais. Nada foi enviado."
        case .notGathered: "Não deu para reunir o trabalho\(owners). Nada foi enviado."
        }
    }

    /// Also with what does not fit in the notice.
    var wholeText: String {
        guard reason == .toResume else { return text }
        return "Não deu para saber qual conversa \(Agent.list(from, "do")) é deste terminal. " + text
    }
}

extension DialogContent {
    /// Before what was said to some agents goes to another one, which is of another company.
    static func handoff(_ question: HandoffQuestion) -> DialogContent {
        let agent = question.to.displayName, hasMany = question.from.count > 1
        let owners = Agent.list(question.from, "o")
        let receiver = "para \(question.to.company), empresa do \(agent)."
        let text = switch (question.leftOutBeginning, hasMany) {
        case (false, false): "A conversa com \(owners) vai \(receiver)"
        case (false, true): "As conversas com \(owners) vão \(receiver)"
        case (true, false): "Só a parte mais recente da conversa com \(owners) vai \(receiver)"
        case (true, true): "Só a parte mais recente das conversas com \(owners) vai \(receiver)"
        }
        var paragraphs: [Paragraph] = []
        if question.leftOutBeginning {
            paragraphs.append(.support(
                "\(hasMany ? "As conversas são longas" : "A conversa é longa"), e o começo fica de fora. "
                    + "Se algo de lá importar, conte ao \(agent) depois."
            ))
        }
        if !question.mayMiss.isEmpty {
            let owners = question.mayMiss.map { "do \($0.displayName)" }.joined(separator: " ou ")
            paragraphs.append(.support(
                "Pode haver outra conversa \(owners) desta pasta, do mesmo período, que fica de fora. "
                    + "Se ela for deste terminal, conte ao \(agent) o que importar."
            ))
        }
        paragraphs.append(whatElseGoes(
            question.head, letters: question.mayMiss.isEmpty ? Metrics.Dialog.branchLetters : Metrics.Dialog.shortBranchLetters
        ))
        if question.from.contains(where: \.mayKeepUndone) {
            paragraphs.append(.support("Um trecho desfeito com /rewind também vai, se nenhuma mensagem foi enviada depois."))
        }
        paragraphs.append(.support("Vale só para este envio."))
        return DialogContent(
            paragraphs: paragraphs,
            title: "Enviar o trabalho ao \(agent)?",
            text: text,
            buttons: [
                Button(title: "Não enviar", width: Metrics.Dialog.alertBackWidth),
                Button(title: "Enviar ao \(agent)", style: .primary, width: Metrics.Dialog.sendWidth),
            ],
            sends: true
        )
    }

    /// Outside Git there is no place nor files to tell of.
    private static func whatElseGoes(_ head: HandoffHead?, letters: Int) -> Paragraph {
        let secrets = "Uma senha ou um trecho de arquivo escrito na conversa vai junto."
        func whole(_ place: String) -> String {
            "Vão também \(place) e a lista de arquivos alterados, com a indicação dos que estão sem commit. \(secrets)"
        }
        switch head {
        case .branch(let name):
            let name = CleanName.withoutControls(name), short = truncateMiddle(name, to: letters)
            return .support(whole("a branch \(short)"), spoken: short == name ? nil : whole("a branch \(name)"))
        case .commit(let start): return .support(whole("o commit \(CleanName.clean(start))"))
        case nil: return .support(secrets)
        }
    }
}

/// How to open Codex so that Nexo knows its conversation. Nexo only says it: the person is who types the command.
enum CodexGuide: Equatable, Sendable {
    /// The one that is open now is not followed by Nexo.
    case connect
    /// The one that is open now can go on with what this agent did.
    case start(from: Agent)
    /// The one that already left had a conversation that this agent asked for.
    case recognize(to: Agent)

    var command: String { if case .start = self { "nexo codex" } else { "nexo codex resume" } }
}

extension DialogContent {
    static func codex(_ guide: CodexGuide) -> DialogContent {
        let limits = "Com --add-dir, --worktree ou --profile, o Codex abre sem ligação e avisa no terminal. "
            + "O comando /cd não funciona com “nexo codex”."
        let inUse = "Se a conversa abrir só para leitura, ela ainda está em uso no Codex anterior. "
            + "Saia, espere cerca de um minuto e tente de novo."
        let title: String, text: String, paragraphs: [Paragraph]
        switch guide {
        case .connect:
            title = "Este Codex não está ligado ao Nexo"
            text = "Feche este Codex, use este comando no mesmo terminal e escolha a conversa:"
            paragraphs = [.command(guide.command), .support(inUse), .support(limits)]
        case .start(let agent):
            title = "Continuar no Codex"
            text = "Feche este Codex e abra de novo com este comando, no mesmo terminal:"
            paragraphs = [
                .command(guide.command),
                .support(
                    "Assim ele pode continuar o trabalho do \(agent.displayName). "
                        + "Nada é instalado, e o comando “codex” continua como é."
                ),
                .support("Na primeira vez, ele pode pedir sua permissão no terminal."),
                .support("Aceita as opções do “codex”. \(limits)"),
            ]
        case .recognize(let agent):
            let name = agent.displayName
            title = "A conversa do Codex não foi reconhecida"
            text = "Nada foi enviado ao \(name)."
            paragraphs = [
                .support("O Codex não estava ligado ao Nexo, e não dá para saber qual conversa estava neste terminal."),
                .support(
                    // Opened again as `codex`, it could not ask.
                    agent == .codex
                        ? "Saia do Codex, use este comando e escolha a conversa. Depois, peça de novo a ele."
                        : "Saia do \(name), use este comando e escolha a conversa. Depois, saia do Codex e abra o \(name) de novo."
                ),
                .command(guide.command), .support(inUse),
            ]
        }
        return DialogContent(
            paragraphs: paragraphs, title: title, text: text,
            buttons: [
                Button(title: "Fechar", width: Metrics.Dialog.alertBackWidth),
                Button(title: "Copiar comando", style: .primary, width: Metrics.Dialog.sendWidth),
            ]
        )
    }
}
