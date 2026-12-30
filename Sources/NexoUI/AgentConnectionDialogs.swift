import AppKit

/// Structured body of strong, support, and monospace command blocks for CLI confirmation dialogs.
/// Scrolls automatically only when a long custom path pushes content past a short window.
final class DialogBlocksView: DialogListView {
    private enum RenderedBlock {
        case strong(TextLabel)
        case support(TextLabel)
        case mono([TextLabel])
    }

    private let rendered: [RenderedBlock]
    private var measuredWidth: CGFloat?
    private(set) var naturalHeight: CGFloat = 0
    override var documentHeight: CGFloat { naturalHeight }
    override var fadeHeight: CGFloat { Metrics.AgentDialog.fadeHeight }
    override var step: CGFloat { Metrics.AgentDialog.textPitch }

    init(blocks: [DialogContent.Block], theme: Theme) {
        let tokens = Tokens.of(theme)
        rendered = blocks.map { block in
            switch block {
            case .strong(let text):
                let label = TextLabel(text, font: Fonts.alertText, color: tokens.text.ns, lines: .max)
                label.linePitch = Metrics.AgentDialog.textPitch
                return .strong(label)
            case .support(let text):
                let label = TextLabel(text, font: Fonts.secondaryText, color: tokens.secondary.ns, lines: .max)
                label.linePitch = Metrics.AgentDialog.textPitch
                return .support(label)
            case .mono(let lines):
                let labels = lines.map { line in
                    let label = TextLabel(line, font: Fonts.agentDialogMono, color: tokens.text.ns, lines: .max)
                    label.linePitch = Metrics.AgentDialog.monoPitch
                    return label
                }
                return .mono(labels)
            }
        }
        super.init(theme: theme)
        scrollView.setAccessibilityLabel("Detalhes do comando")
        for block in rendered {
            switch block {
            case .strong(let label), .support(let label):
                documentView.addSubview(label)
            case .mono(let labels):
                labels.forEach(documentView.addSubview)
            }
        }
    }

    override func apply(_ theme: Theme) {
        super.apply(theme)
        let tokens = Tokens.of(theme)
        for block in rendered {
            switch block {
            case .strong(let label):
                label.color = tokens.text.ns
            case .support(let label):
                label.color = tokens.secondary.ns
            case .mono(let labels):
                labels.forEach { $0.color = tokens.text.ns }
            }
        }
    }

    func measure(width: CGFloat) {
        guard measuredWidth != width else { return }
        measuredWidth = width
        typealias A = Metrics.AgentDialog
        var cursorY: CGFloat = 0
        var lastGap: CGFloat = 0
        for block in rendered {
            switch block {
            case .strong(let label):
                let count = max(1, label.lineCount(forWidth: width))
                let height = CGFloat(count) * A.textPitch
                label.frame = CGRect(x: 0, y: cursorY, width: width, height: height)
                let advance = max(A.strongMinAdvance, height + A.paragraphGap)
                cursorY += advance
                lastGap = advance - height
            case .support(let label):
                let count = max(1, label.lineCount(forWidth: width))
                let height = CGFloat(count) * A.textPitch
                label.frame = CGRect(x: 0, y: cursorY, width: width, height: height)
                cursorY += height + A.paragraphGap
                lastGap = A.paragraphGap
            case .mono(let labels):
                for label in labels {
                    let count = max(1, label.lineCount(forWidth: width))
                    let height = CGFloat(count) * A.monoPitch
                    label.frame = CGRect(x: 0, y: cursorY, width: width, height: height)
                    cursorY += height
                }
                cursorY += A.monoGap
                lastGap = A.monoGap
            }
        }
        naturalHeight = max(0, cursorY - lastGap)
    }
}

extension DialogContent {
    static func agentConfirmation(
        _ request: AgentConfirmationRequest,
        channel: AgentChannelIdentity
    ) -> DialogContent {
        switch request {
        case .installClaude(let plan):
            return cliAskClaude(plan: plan)
        case .installAntigravity(let plan):
            return cliAskAntigravity(plan: plan)
        case .connectCodex(let plan):
            return cliAskCodex(plan: plan)
        case .remove(let agent):
            return cliRemove(agent: agent, channel: channel)
        }
    }

    /// Screen 03 (`cliAsk`) and reinstall variant: confirm installing or reinstalling the Claude Code plugin.
    static func cliAskClaude(plan: AgentInstallPlan) -> DialogContent {
        let heading = plan.commands.count == 1 ? "O Nexo roda este comando:" : "O Nexo roda estes comandos:"
        if plan.isReinstall {
            return DialogContent(
                blocks: [
                    .strong(heading),
                    .mono(plan.displayCommands),
                    .support("Eles gravam nos mesmos lugares da instalação: ~/.claude/settings.json e ~/.claude/plugins/. Login e credenciais não são tocados."),
                    .support("Vale para todos os projetos, quando o Claude Code abrir de novo."),
                ],
                layout: .alert,
                title: "Reinstalar o auxiliar no Claude Code?",
                text: "",
                secondary: "",
                buttons: [
                    Button(title: "Agora não", width: Metrics.AgentDialog.buttonWidth),
                    Button(title: "Reinstalar", style: .primary, width: Metrics.AgentDialog.buttonWidth),
                ]
            )
        }
        return DialogContent(
            blocks: [
                .strong(heading),
                .mono(plan.displayCommands),
                .support("Eles gravam em dois lugares:"),
                .mono(plan.targetFiles),
                .support("No primeiro, entram extraKnownMarketplaces e enabledPlugins, e a ordem do resto pode mudar. No segundo, uma cópia do plugin e dois registros. Login e credenciais não são tocados."),
                .support("Vale para todos os projetos, quando o Claude Code abrir de novo. Na primeira vez, ele pode pedir sua permissão no terminal. Dá para remover no mesmo painel."),
            ],
            layout: .alert,
            title: "Instalar o auxiliar no Claude Code?",
            text: "",
            secondary: "",
            buttons: [
                Button(title: "Agora não", width: Metrics.AgentDialog.buttonWidth),
                Button(title: "Instalar", style: .primary, width: Metrics.AgentDialog.buttonWidth),
            ]
        )
    }

    /// Screen 17 (`cliAskAgy`) and reinstall variant: confirm installing or reinstalling the Antigravity plugin (helper + hook).
    static func cliAskAntigravity(plan: AgentInstallPlan) -> DialogContent {
        if plan.isReinstall {
            return DialogContent(
                blocks: [
                    .strong("O Nexo roda este comando:"),
                    .mono(plan.displayCommands),
                    .support("Ele grava nos mesmos lugares da instalação: \(plan.targetFiles.joined(separator: " e ")). Login e credenciais não são tocados."),
                    .support("Vale para todos os projetos, quando o Antigravity abrir de novo."),
                ],
                layout: .alert,
                title: "Reinstalar o auxiliar no Antigravity?",
                text: "",
                secondary: "",
                buttons: [
                    Button(title: "Agora não", width: Metrics.AgentDialog.buttonWidth),
                    Button(title: "Reinstalar", style: .primary, width: Metrics.AgentDialog.buttonWidth),
                ]
            )
        }
        return DialogContent(
            blocks: [
                .strong("O Nexo roda este comando:"),
                .mono(plan.displayCommands),
                .support("Ele grava em dois lugares:"),
                .mono(plan.targetFiles),
                .support("O primeiro é a pasta do plugin do Nexo, com o auxiliar e o gancho. No segundo, entra só uma linha. Login e credenciais não são tocados."),
                .support("Na primeira vez, ele pede sua permissão no terminal."),
                .support("Vale para todos os projetos, quando o Antigravity abrir de novo. Dá para remover no mesmo painel."),
            ],
            layout: .alert,
            title: "Instalar o auxiliar no Antigravity?",
            text: "",
            secondary: "",
            buttons: [
                Button(title: "Agora não", width: Metrics.AgentDialog.buttonWidth),
                Button(title: "Instalar", style: .primary, width: Metrics.AgentDialog.buttonWidth),
            ]
        )
    }

    /// Screen 04 (`cliAskCodex`): ready for 33c when `AgentConnectionFeature.includesCodex` is enabled.
    static func cliAskCodex(plan: AgentInstallPlan) -> DialogContent {
        DialogContent(
            blocks: [
                .strong("O Nexo roda este comando:"),
                .mono(plan.displayCommands),
                .strong("E muda o título das janelas do Codex:"),
                .support("Ele passa a mostrar um código da conversa em todos os apps de terminal. É assim que o Nexo sabe qual conversa está em cada terminal."),
                .support("Os dois ficam em ~/.codex/config.toml. Login e credenciais não são tocados."),
                .support("Na primeira vez, ele pede sua permissão no terminal."),
                .support("Vale para todos os projetos, quando o Codex abrir de novo. Desligar, no mesmo painel, devolve o título de antes."),
            ],
            layout: .alert,
            title: "Ligar também o Codex aberto com “codex”?",
            text: "",
            secondary: "",
            buttons: [
                Button(title: "Agora não", width: Metrics.AgentDialog.buttonWidth),
                Button(title: "Ligar", style: .primary, width: Metrics.AgentDialog.buttonWidth),
            ]
        )
    }

    /// Screen 09 (`cliRemove`): confirm removing an installed CLI helper or disconnecting plain `codex`.
    static func cliRemove(agent: AgentCLIKind, channel: AgentChannelIdentity) -> DialogContent {
        switch agent {
        case .claudeCode:
            return DialogContent(
                blocks: [
                    .strong("Ele deixa de trocar trabalho e perguntas com outros agentes, em todos os projetos."),
                    .support("Os cabos dele ficam parados. Os terminais continuam abertos."),
                    .support("O plugin do Nexo sai da lista do Claude Code. Fica uma cópia sem uso em ~/.claude/plugins/cache/, e podem ficar duas chaves vazias em ~/.claude/settings.json."),
                ],
                layout: .alert,
                title: "Remover o auxiliar do Claude Code?",
                text: "",
                secondary: "",
                buttons: [
                    Button(title: "Voltar", width: Metrics.AgentDialog.buttonWidth),
                    Button(title: "Remover", style: .destructive, width: Metrics.AgentDialog.buttonWidth),
                ]
            )

        case .antigravity:
            return DialogContent(
                blocks: [
                    .strong("Ele deixa de trocar trabalho e perguntas com outros agentes, em todos os projetos."),
                    .support("Os cabos dele ficam parados. Os terminais continuam abertos."),
                    .support("Saem só a pasta do plugin do Nexo e a linha dele em ~/.gemini/config/import_manifest.json."),
                ],
                layout: .alert,
                title: "Remover o auxiliar do Antigravity?",
                text: "",
                secondary: "",
                buttons: [
                    Button(title: "Voltar", width: Metrics.AgentDialog.buttonWidth),
                    Button(title: "Remover", style: .destructive, width: Metrics.AgentDialog.buttonWidth),
                ]
            )

        case .codex:
            return DialogContent(
                blocks: [
                    .strong("O Codex aberto com “nexo codex” continua ligado."),
                    .support("Saem o item \(channel.pluginName) e o título das janelas de ~/.codex/config.toml. O título de antes volta."),
                ],
                layout: .alert,
                title: "Desligar o Codex aberto com “codex”?",
                text: "",
                secondary: "",
                buttons: [
                    Button(title: "Voltar", width: Metrics.AgentDialog.buttonWidth),
                    Button(title: "Desligar", style: .destructive, width: Metrics.AgentDialog.buttonWidth),
                ]
            )
        }
    }
}
