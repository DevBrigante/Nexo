import AppKit
import NexoCanvas
import NexoProtocol
import NexoStorage

/// What a question says, and its answers. An answer is the position of its button.
struct DialogContent {
    @MainActor
    enum Layout {
        case closing, alert
        /// To close the app, and when what is open could not be saved. Both have three buttons.
        case quit, save
        /// About a folder, and about where the one of a project went.
        case folder, locate
        /// A worktree that was not made, and its folder that has something in it. In the same places as the two above.
        case worktree, occupied
        /// A feedback that nobody sent.
        case discard

        /// Of the card, at the least, in the compact measures. Like the ones of the buttons.
        var width: CGFloat {
            switch self {
            case .closing: Metrics.Modal.closingWidth
            case .alert, .quit, .save, .folder, .worktree: Metrics.Modal.questionWidth
            case .locate, .occupied: Metrics.Modal.locateWidth
            case .discard: Metrics.Modal.discardWidth
            }
        }

        /// Where the lines below the first one end, when they end sooner than the card does, for letters of 14.
        var secondaryWidth: CGFloat? {
            switch self {
            case .quit: Metrics.Modal.leaveLine
            case .occupied: Metrics.Modal.occupiedLine
            default: nil
            }
        }
        var noteWidth: CGFloat? { self == .quit ? Metrics.Modal.endLine : nil }

        /// Of the first line, which stands out.
        var textWeight: CGFloat {
            switch self {
            case .closing, .alert, .quit, .save: 600
            case .folder, .worktree: 500
            case .locate: 550
            case .occupied, .discard: 400
            }
        }
    }

    struct Button {
        var title: String
        var style = ActionButton.Style.normal
        /// `nil` when the title decides.
        var width: CGFloat?
    }

    enum UpdateBody {
        case found(notes: String, busy: Bool)
        case loss(warning: String?)
    }

    enum Paragraph: Equatable {
        /// `spoken` is for VoiceOver, with the whole name, when the text has it shortened.
        case support(String, spoken: String? = nil)
        /// To run in a terminal, in a line of its own.
        case command(String)
    }

    enum Block: Equatable, Sendable {
        case strong(String)
        case support(String)
        case mono([String])
    }

    var allowsProjectSwitch = false
    /// Below `text`, in the place of `secondary` and `note`, when there are more than two or a command among them.
    var paragraphs: [Paragraph] = []
    var updateBody: UpdateBody?
    /// Structured text and monospace command blocks used by CLI confirmation dialogs (`cliAsk`, `cliAskAgy`, `cliRemove`).
    var blocks: [Block] = []
    var layout = Layout.alert
    var title: String
    /// To VoiceOver, with the whole name, when `title` has it shortened. The same for the other texts.
    var spokenTitle: String?
    var text: String
    var spokenText: String?
    var textLines = Metrics.Dialog.textLines
    /// One row per running program, shown below `text` when non-empty.
    var programs: [ProgramList.Item] = []
    var secondary = ""
    var secondaryLeadIn: String?
    var spokenSecondary: String?
    /// One more line, below the secondary text.
    var note: String?
    var noteLeadIn: String?
    /// Whether the worktrees leave the canvas behind it, as when their terminals are not there yet.
    var hidesAreas = false
    /// From left to right. The first one changes nothing: it gets the keyboard, and Esc and the X do the same.
    var buttons: [Button]
    /// A yes sends something out of the Mac. See `Clickable.needsOwnClick`.
    var sends = false
    /// The question goes away if this terminal ends.
    var terminal: TerminalID?
}

extension DialogContent {
    static func workspaceRemoval(_ project: String) -> DialogContent {
        DialogContent(
            title: "Remover “\(truncateMiddle(project, to: Metrics.Dialog.nameLetters))” da lista?",
            spokenTitle: "Remover “\(project)” da lista?",
            text: "A pasta e os arquivos continuam no Mac.",
            secondary: "Para voltar ao mesmo canvas, abra a pasta de novo.",
            buttons: [Button(title: "Cancelar"), Button(title: "Remover da lista", style: .destructive)]
        )
    }

    static func repeatedCrash(_ count: Int, project: String, running: Bool) -> DialogContent {
        let message = "Aconteceu \(count) vezes seguidas em \(CleanName.withoutControls(project))."
        return DialogContent(
            allowsProjectSwitch: true, title: "O Nexo fechou ao abrir este projeto",
            text: message, spokenText: message, textLines: Metrics.Dialog.recoveryLines,
            secondary: running ? "Os programas continuam rodando, mesmo sem aparecer aqui."
                : "Você pode continuar sem os terminais. Nada salvo é apagado.",
            note: running ? "Nada salvo é apagado. Os outros projetos abrem normalmente." : "Os outros projetos abrem normalmente.",
            hidesAreas: true,
            buttons: [
                Button(title: "Continuar sem os terminais", width: Metrics.Dialog.continueWithoutWidth),
                Button(title: "Tentar de novo", style: .primary, width: Metrics.Dialog.retryOpeningWidth),
            ]
        )
    }

    static func closing(_ terminal: TerminalID, program: String?, folder: String, home: String) -> DialogContent {
        let clean = CleanName.withoutControls(program ?? "")
        let name = clean.isEmpty ? "Um programa" : clean
        return DialogContent(
            layout: .closing,
            title: "Fechar este terminal?",
            text: "\(name) está em execução na pasta \(ProgramList.name(ofFolder: folder, home: home)).",
            textLines: Metrics.Dialog.explanationLines,
            secondary: "Fechar interrompe a tarefa.",
            buttons: [
                Button(title: "Cancelar", width: Metrics.Dialog.cancelWidth),
                Button(title: "Fechar terminal", style: .destructive, width: Metrics.Dialog.closeWidth),
            ],
            terminal: terminal
        )
    }

    static func question(_ question: QuitFlow.Question, home: String) -> DialogContent {
        typealias D = Metrics.Dialog
        let lost = "Ao sair sem salvar, o que mudou desde a última gravação se perde."
        let saveButtons = [
            Button(title: "Voltar", width: D.alertBackWidth),
            Button(title: "Sair sem salvar", width: D.saveWithoutWidth),
            Button(title: "Tentar de novo", style: .primary, width: D.saveRetryWidth),
        ]
        switch question {
        case .running(let programs, let chats):
            let items = ProgramList.items(programs, chats, home: home)
            let last = chats.isEmpty ? "o último programa terminar" : programs.isEmpty ? "o último chat terminar" : "tudo terminar"
            return DialogContent(
                layout: .quit,
                title: "Encerrar o Nexo?",
                text: ProgramList.heading(count: programs.count, chats: chats.count),
                programs: items,
                secondary: "Deixar rodando fecha só a janela. O Nexo se encerra 30 minutos depois que \(last).",
                secondaryLeadIn: "Deixar rodando",
                note: "Encerrar tudo interrompe \(ProgramList.what(programs.count, chats: chats.count)). " + (programs.isEmpty
                    ? "Ao reabrir, as conversas continuam guardadas. Nada roda de novo sozinho."
                    : "Ao reabrir, os terminais voltam com o texto anterior, prontos para novos comandos. Nada roda de novo sozinho."),
                noteLeadIn: "Encerrar tudo",
                buttons: [
                    Button(title: "Cancelar", width: D.quitCancelWidth),
                    Button(title: "Deixar rodando", width: D.quitLeaveWidth),
                    Button(title: "Encerrar tudo", style: .destructive, width: D.quitEndWidth),
                ]
            )
        case .layoutNotSaved:
            return DialogContent(
                layout: .save,
                title: "Não foi possível salvar o layout",
                text: "Os terminais continuam ativos no Mac.",
                secondary: "Libere espaço e tente salvar as posições de novo.",
                note: lost,
                buttons: saveButtons
            )
        case .textNotSaved:
            return DialogContent(
                layout: .save,
                title: "Não foi possível salvar o texto dos terminais",
                text: "Os terminais continuam ativos no Mac.",
                secondary: "Libere espaço e tente de novo.",
                note: lost,
                buttons: saveButtons
            )
        case .chatNotSaved:
            return DialogContent(
                layout: .save,
                title: "Não foi possível salvar os chats",
                text: "Nada foi encerrado.",
                secondary: "Libere espaço e tente de novo.",
                note: lost,
                buttons: saveButtons
            )
        case .notesNotSaved:
            return DialogContent(
                layout: .save,
                title: "Não foi possível salvar as notas",
                text: "O que você escreveu continua na tela.",
                secondary: "Libere espaço e tente de novo.",
                note: lost,
                buttons: saveButtons
            )
        case .filesLate(let names):
            let isOne = names.count == 1
            return DialogContent(
                layout: .closing,
                title: "Salvar \(files(names)) antes de sair?",
                text: isOne ? "Esta nota tem alterações ainda não gravadas." : "Estas notas têm alterações ainda não gravadas.",
                secondary: "",
                buttons: [
                    Button(title: "Cancelar", width: D.cancelWidth),
                    Button(title: "Salvar e sair", style: .primary, width: D.closeWidth),
                ]
            )
        case .filesUndecided(let names):
            let isOne = names.count == 1
            return DialogContent(
                title: "Sair sem salvar \(files(names))?",
                text: isOne ? "O arquivo não recebeu suas últimas alterações."
                    : "Os arquivos não receberam suas últimas alterações.",
                secondary: isOne ? "O rascunho fica neste Mac, para você revisar quando voltar."
                    : "Os rascunhos ficam neste Mac, para você revisar quando voltar.",
                buttons: [
                    Button(title: "Cancelar", width: D.alertBackWidth),
                    Button(title: "Sair e manter rascunho", style: .primary, width: D.alertPrimaryWidth),
                ]
            )
        case .silentService:
            return DialogContent(
                title: "O serviço do Nexo não respondeu",
                text: "Os terminais podem continuar rodando.",
                secondary: "",
                buttons: [
                    Button(title: "Voltar", width: D.alertBackWidth),
                    Button(title: "Sair assim mesmo", style: .primary, width: D.alertPrimaryWidth),
                ]
            )
        }
    }

    private static func files(_ names: [String]) -> String {
        names.count == 1 ? ProgramList.short(CleanName.clean(names[0])) : "\(names.count) notas"
    }

    /// The file of a note is not where it was. `hasText` when Nexo still has what it said.
    static func markdownLost(_ name: String, hasText: Bool) -> DialogContent {
        let locate = Button(title: "Localizar arquivo…", style: .primary, width: Metrics.Dialog.locateWidth)
        let back = Button(title: "Voltar", width: Metrics.Dialog.locateBackWidth)
        return DialogContent(
            layout: .locate, title: "Onde está \(files([name]))?", spokenTitle: "Onde está \(CleanName.clean(name))?",
            text: "O arquivo foi movido ou excluído.",
            secondary: hasText ? "O último conteúdo está preservado aqui." : "Nada foi apagado pelo Nexo.",
            note: hasText ? "Selecione o arquivo ou salve uma cópia." : "Selecione o arquivo para continuar.",
            buttons: hasText ? [back, Button(title: "Salvar uma cópia…"), locate] : [back, locate]
        )
    }

    private static func aboutMarkdown(_ title: String, _ text: String, _ secondary: String, _ action: String) -> DialogContent {
        DialogContent(
            title: title, text: text, secondary: secondary,
            buttons: [
                Button(title: "Voltar", width: Metrics.Dialog.alertBackWidth),
                Button(title: action, style: .primary, width: Metrics.Dialog.alertPrimaryWidth),
            ]
        )
    }

    static let markdownDenied = aboutMarkdown(
        "Acesso à nota revogado", "O arquivo está em uma pasta sem permissão de leitura.",
        "Permita a leitura no Finder ou escolha onde ele está.", "Localizar arquivo…"
    )

    static let markdownWrong = aboutMarkdown(
        "O arquivo selecionado é diferente", "O conteúdo não corresponde ao último arquivo lido.",
        "As duas versões ficam disponíveis para comparação.", "Comparar versões"
    )

    /// What the person had written in the file when the window ended.
    static func markdownDraft(_ name: String) -> DialogContent {
        aboutMarkdown(
            "O Nexo fechou inesperadamente", "Foi encontrado um rascunho local de \(files([name])).",
            "Compare com o arquivo em disco antes de salvar.", "Revisar rascunho"
        )
    }

    /// The person takes the note off the canvas, and only Nexo has some of what is in it.
    static func markdownRemoval(_ name: String, isEdited: Bool, _ trouble: MarkdownNote.Trouble?) -> DialogContent {
        let text = if isEdited { "O arquivo não recebeu suas últimas alterações." } else {
            switch trouble {
            case .missing: "O arquivo não foi encontrado."
            case .denied: "Sem permissão para ler o arquivo."
            case .tooLarge: "O arquivo passou de 1 MB, o limite de uma nota."
            case .notText: "O arquivo não é mais um texto em UTF-8."
            case .unreadable, nil: "O Mac não conseguiu ler o arquivo."
            }
        }
        return DialogContent(
            layout: .save, title: "Remover \(files([name])) do canvas?", spokenTitle: "Remover \(CleanName.clean(name)) do canvas?",
            text: text,
            secondary: isEdited ? "Ao remover, o rascunho se perde."
                : "Ao remover, o último conteúdo guardado aqui se perde.",
            buttons: [
                Button(title: "Voltar", width: Metrics.Dialog.alertBackWidth),
                Button(title: "Remover", style: .destructive, width: Metrics.Dialog.saveRetryWidth),
                Button(title: "Salvar uma cópia…", style: .primary, width: Metrics.Dialog.saveRetryWidth),
            ]
        )
    }

    static let damagedLayout = DialogContent(
        title: "Layout indisponível",
        text: "A última gravação do layout está incompleta.",
        secondary: "A cópia anterior abre sem executar comandos.",
        buttons: [
            Button(title: "Voltar", width: Metrics.Dialog.alertBackWidth),
            Button(title: "Usar cópia anterior", style: .primary, width: Metrics.Dialog.alertPrimaryWidth),
        ]
    )

    static func otherVersion(_ service: HelloResponse, home: String, windowVersion: Int = protocolVersion) -> DialogContent {
        let running = service.runningPrograms
        let items = ProgramList.items(running.map { ($0.program, $0.folder) }, home: home)
        let ending = if service.version < firstVersionKeepingText {
            "Essa versão não guardava o texto, e os terminais abertos não voltam."
        } else if service.version <= windowVersion {
            "Eles voltam no mesmo lugar, com o texto anterior e um shell novo."
        } else {
            "Este Nexo é mais antigo, e os terminais podem não voltar."
        }
        return DialogContent(
            title: "Os terminais abertos são de outra versão do Nexo",
            text: items.isEmpty ? "Nenhum programa está rodando." : "Encerrar vai parar:",
            programs: items,
            secondary: ending,
            hidesAreas: true,
            buttons: [
                Button(title: "Sair", width: Metrics.Dialog.alertBackWidth),
                Button(title: "Encerrar e continuar", style: .primary, width: Metrics.Dialog.alertPrimaryWidth),
            ]
        )
    }

    /// The service of another version could not save, and ended nothing.
    static let otherVersionNotSaved = DialogContent(
        title: "Não foi possível salvar o texto dos terminais",
        text: "Os terminais continuam ativos no Mac.",
        secondary: "Libere espaço e tente de novo.",
        hidesAreas: true,
        buttons: [
            Button(title: "Voltar", width: Metrics.Dialog.alertBackWidth),
            Button(title: "Tentar de novo", style: .primary, width: Metrics.Dialog.alertPrimaryWidth),
        ]
    )
}

extension HelloResponse {
    /// The terminals with a program, also in the background or suspended.
    var runningPrograms: [Summary] { terminals.filter { $0.program != nil } }
}

/// Running programs formatted for dialogs and folder names shared across the window.
enum ProgramList {
    static let maxLetters = 24

    struct Item: Equatable, Sendable {
        let name: String
        let folder: String
        let fullFolder: String
    }

    static func items(_ programs: [(name: String?, folder: String)], home: String) -> [Item] {
        programs.map { program in
            let clean = CleanName.withoutControls(program.name ?? "")
            let folderName = self.name(ofFolder: program.folder, home: home)
            let fullFolder = CleanName.withoutControls(TerminalFrameView.abbreviate(program.folder, home: home))
            return Item(
                name: clean.isEmpty ? "Um programa" : clean,
                folder: folderName,
                fullFolder: fullFolder.isEmpty ? folderName : fullFolder
            )
        }
    }

    /// Every chat comes after the programs, with the name of its agent before the one of the conversation.
    static func items(_ programs: [RunningProgram], _ chats: [RunningChat], home: String) -> [Item] {
        items(programs.map { ($0.program, $0.folder) }, home: home) + chats.map { chat in
            let agent = chat.provider.displayName, title = CleanName.withoutControls(chat.title)
            var item = items([(title.isEmpty ? agent : "\(agent) · \(title)", chat.folder)], home: home)[0]
            // Its folder is of Nexo, and has no name that says anything.
            if chat.identity.chat.project == nil { item = Item(name: item.name, folder: "Sem projeto", fullFolder: "Sem projeto") }
            return item
        }
    }

    static func heading(count: Int, chats: Int = 0) -> String {
        func text(_ number: Int, _ name: String) -> String? { number == 0 ? nil : "\(number) \(name)\(number == 1 ? "" : "s")" }
        return "Em execução  ·  " + [text(count, "programa"), text(chats, "chat")].compactMap(\.self).joined(separator: " e ")
    }

    /// What ends with Nexo.
    static func what(_ programs: Int, chats: Int) -> String {
        chats == 0 ? "os programas" : programs == 0 ? "os chats" : "os programas e os chats"
    }

    /// Only the last component, or `~`.
    static func name(ofFolder folder: String, home: String) -> String {
        if folder == home { return "~" }
        let name = CleanName.withoutControls(URL(filePath: folder).lastPathComponent)
        return name.isEmpty ? "/" : name
    }

    static func short(_ name: String) -> String {
        name.count > maxLetters ? name.prefix(maxLetters - 1) + "…" : name
    }
}

extension DialogContent {
    static func openingData(_ problem: DataStore.Problem) -> DialogContent {
        let quit = Button(title: "Encerrar", width: Metrics.Dialog.alertBackWidth)
        let retry = Button(title: "Tentar de novo", style: .primary, width: Metrics.Dialog.saveRetryWidth)
        let text: String
        let note: String
        switch problem {
        case .newer:
            return DialogContent(
                title: "Estes dados são de uma versão mais nova",
                text: "Este Nexo é mais antigo e não consegue abrir seus projetos.",
                secondary: "Nada foi alterado. Abra a versão mais nova para continuar.",
                buttons: [quit]
            )
        case .openingNoSpace:
            return DialogContent(
                title: "Não foi possível abrir os dados do Nexo",
                text: "Falta espaço neste Mac.",
                secondary: "Libere espaço e tente de novo.",
                buttons: [quit, retry]
            )
        case .accessDenied, .unreadable, .serviceRunning:
            let denied = problem == .accessDenied
            return DialogContent(
                title: "Não foi possível abrir os dados do Nexo",
                text: denied ? "O Nexo não tem acesso à pasta dos dados." : "O Nexo não conseguiu ler a pasta dos dados.",
                secondary: denied
                    ? "Nada foi alterado. Confira a permissão da pasta e tente de novo."
                    : "Nada foi alterado. Tente de novo.",
                buttons: [quit, retry]
            )
        case .noSpace:
            text = "Falta espaço neste Mac."
            note = "Libere espaço e tente de novo."
        case .noAccess:
            text = "O Nexo não tem acesso à pasta dos dados."
            note = "Confira a permissão da pasta e tente de novo."
        case .other:
            text = "Os dados continuam como estavam."
            note = "Tente de novo."
        }
        return DialogContent(
            title: "Não foi possível guardar uma cópia dos dados",
            text: text,
            secondary: "A cópia vem antes de atualizar o formato. Nada mudou nos dados.",
            note: note,
            buttons: [quit, retry]
        )
    }
}
