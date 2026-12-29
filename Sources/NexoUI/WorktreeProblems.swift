import CoreGraphics
import NexoProtocol

enum WorktreeField: Equatable, Sendable {
    case base, branch, folder, files
}

/// What is wrong with a field of the form, below it.
struct FieldProblem: Equatable, Sendable {
    var field: WorktreeField
    var text: String

    /// `nil` for what no field can put right.
    init?(_ problem: WorktreeProblem?) {
        switch problem {
        case .blankName: self.init(.branch, "Dê um nome à nova branch.")
        case .invalidName: self.init(.branch, "Use um nome válido, como feat/exportar.")
        // In a new repository a branch may be in use before it exists, and its name is taken all the same.
        case .branchExists, .branchInUse: self.init(.branch, "Já existe uma branch com esse nome.")
        case .nameConflict(let branch):
            self.init(.branch, "O nome entra em conflito com a branch \(WorktreePresentation.cleanBranch(branch)).")
        case .branchMissing: self.init(.base, "Essa branch não existe mais.")
        case .folderInvalid, .folderOccupied: self.init(.folder, "Escolha uma pasta vazia ou um caminho novo.")
        case .folderDenied: self.init(.folder, "Selecione uma pasta a que você tenha acesso.")
        case .needsPrograms, .conditionalSettings, .filesMissing, .gitBusy, .noSpace, .denied, .tooSlow, .interrupted, .other, nil:
            return nil
        }
    }

    private init(_ field: WorktreeField, _ text: String) {
        self.field = field
        self.text = text
    }
}

/// What the second button of the question about a failure does. The first one goes back to what was filled in.
enum WorktreeRemedy {
    /// To the folder in the form.
    case review
    case chooseFolder
    /// Shows what there is in the folder.
    case reveal

    /// `nil` where the form cannot change anything.
    init?(_ problem: WorktreeProblem, leavesWorktree: Bool) {
        switch problem {
        case .folderOccupied, .folderInvalid, .folderDenied: self = .chooseFolder
        case .noSpace: self = leavesWorktree ? .reveal : .review
        case .needsPrograms, .conditionalSettings, .filesMissing: return nil
        default: self = .review
        }
    }

    var button: String {
        switch self {
        case .review: "Rever destino"
        case .chooseFolder: "Escolher pasta…"
        case .reveal: "Rever arquivos"
        }
    }
}

extension DialogContent {
    static let gitBusyText = "Outra operação está usando este repositório."
    static let gitBusySecondary = "Aguarde a conclusão antes de tentar novamente."

    /// The worktree was not made, or not all of it.
    static func notCreated(
        _ problem: WorktreeProblem, folder: String, home: String, leavesWorktree: Bool = false
    ) -> DialogContent {
        typealias D = Metrics.Dialog
        let remedy = WorktreeRemedy(problem, leavesWorktree: leavesWorktree)
        let reviewDestination = "Confira a pasta de destino antes de tentar novamente."
        func content(
            _ title: String, _ text: String, _ secondary: String = "", layout: Layout = .worktree,
            back: CGFloat = D.alertBackWidth, other: CGFloat = D.alertPrimaryWidth
        ) -> DialogContent {
            DialogContent(
                layout: layout, title: title, text: text, secondary: secondary,
                buttons: [Button(title: "Voltar", width: back)]
                    + [remedy.map { Button(title: $0.button, style: .primary, width: other) }].compactMap(\.self)
            )
        }
        func notCreated(_ text: String) -> DialogContent { content("A worktree não foi criada", text) }

        switch problem {
        case .folderOccupied:
            let path = CleanName.withoutControls(TerminalFrameView.abbreviate(folder, home: home))
            return content(
                "Pasta de destino ocupada", truncateMiddle(path, to: D.pathLetters),
                "A pasta já contém arquivos. Escolha outro caminho para continuar sem sobrescrevê-los.",
                layout: .occupied, back: D.locateBackWidth, other: D.locateWidth
            )
        case .gitBusy:
            return content("Git ocupado", gitBusyText, gitBusySecondary)
        case .noSpace:
            if !leavesWorktree { return content("Espaço insuficiente", reviewDestination) }
            return content(
                "Espaço insuficiente", "A cópia não terminou. A origem foi preservada.",
                "Confira a pasta parcial antes de tentar novamente."
            )
        case .needsPrograms:
            return notCreated("Este projeto usa programas do Git, como o LFS. Crie a worktree pelo terminal.")
        case .conditionalSettings:
            return notCreated("A configuração do repositório muda conforme a pasta. Crie a worktree pelo terminal.")
        case .filesMissing:
            return notCreated("Faltam arquivos do repositório neste Mac. Crie a worktree pelo terminal.")
        // Only of a branch that exists: the list has no field to say it below.
        case .folderInvalid, .folderDenied: return notCreated(FieldProblem(problem)?.text ?? "")
        case .denied: return notCreated("O macOS recusou a alteração da pasta de destino.")
        case .blankName, .invalidName, .branchExists, .nameConflict, .branchMissing, .branchInUse, .tooSlow,
             .interrupted, .other:
            return notCreated(reviewDestination)
        }
    }
}
