import AppKit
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
        /// Before a worktree leaves.
        case removal

        var shape: Metrics.Dialog.Shape {
            switch self {
            case .closing: .closing
            case .alert: .alert
            case .quit: .quit
            case .save: .save
            case .folder, .worktree: .folder
            case .locate: .locate
            case .occupied: .occupied
            case .removal: .removal
            }
        }

        /// Those of a worktree are lighter.
        private var isLight: Bool { [.worktree, .occupied, .removal].contains(self) }
        var titleFont: NSFont { isLight ? Fonts.formTitle : Fonts.dialogTitle }
        var buttonFont: NSFont { isLight ? Fonts.panelButton : Fonts.button }

        /// Of the first line, which stands out.
        var textFont: NSFont {
            switch self {
            case .closing: Fonts.dialogText
            case .alert, .quit, .save: Fonts.alertText
            case .folder, .worktree: Fonts.folderText
            case .locate: Fonts.locateText
            case .occupied, .removal: Fonts.secondaryText
            }
        }
    }

    struct Button {
        var title: String
        var style = ActionButton.Style.normal
        /// `nil` when the title decides.
        var width: CGFloat?
    }

    var layout = Layout.alert
    var title: String
    /// To VoiceOver, with the whole name, when `title` has it shortened. The same for the other texts.
    var spokenTitle: String?
    var text: String
    var spokenText: String?
    var textLines = Metrics.Dialog.textLines
    var secondary: String
    var spokenSecondary: String?
    /// One more line, below the secondary text.
    var note: String?
    /// From left to right. The first one changes nothing: it gets the keyboard, and Esc and the X do the same.
    var buttons: [Button]
    /// The question goes away if this terminal ends.
    var terminal: TerminalID?
}

extension DialogContent {
    static func closing(_ terminal: TerminalID, program: String?, folder: String, home: String) -> DialogContent {
        DialogContent(
            layout: .closing,
            title: "Fechar este terminal?",
            text: "\(program ?? "Um programa") está em execução em \(ProgramList.name(ofFolder: folder, home: home)).",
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
        case .running(let programs):
            return DialogContent(
                layout: .quit,
                title: "Encerrar o Nexo?",
                text: "Em execução: \(ProgramList.text(programs.map { ($0.program, $0.folder) }, home: home)).",
                textLines: D.listLines,
                secondary: "Deixar rodando mantém tudo em segundo plano, com o Nexo fechado.",
                note: "O Nexo se encerra sozinho 30 minutos depois que tudo terminar.",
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
        let ending = if service.version < firstVersionKeepingText {
            "Essa versão não guardava o texto, e os terminais abertos não voltam."
        } else if service.version <= windowVersion {
            "Os terminais voltam no mesmo lugar, com o texto anterior e um shell novo."
        } else {
            "Este Nexo é mais antigo, e os terminais podem não voltar."
        }
        return DialogContent(
            title: "Os terminais abertos são de outra versão do Nexo",
            text: running.isEmpty
                ? "Nenhum programa está rodando."
                : "Encerrar vai parar: \(ProgramList.text(running.map { ($0.program, $0.folder) }, home: home)).",
            textLines: Metrics.Dialog.listLines,
            secondary: ending,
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

/// "claude em filtros e npm em api"
enum ProgramList {
    static let maxItems = 6
    static let maxLetters = 24

    static func text(_ programs: [(name: String?, folder: String)], home: String) -> String {
        let items = programs.prefix(maxItems).map { program in
            let name = CleanName.withoutControls(program.name ?? "")
            return "\(name.isEmpty ? "um programa" : short(name)) em \(short(self.name(ofFolder: program.folder, home: home)))"
        }
        let rest = programs.count - items.count
        if rest > 0 { return items.joined(separator: ", ") + " e mais \(rest)" }
        guard let last = items.last, items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " e " + last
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
