import CoreGraphics
import NexoProtocol

/// Why a worktree did not leave, or not all of it.
enum RemovalFailure: Equatable, Sendable {
    /// `name` is its branch, or the start of its commit.
    case blocked(RemovalProblem, name: String)
    /// macOS did not take the folder, which is back.
    case refused
    /// The folder is in the Trash, and Git still has the worktree.
    case inTrash
    /// The answer of the service says nothing of the folder, which may be there or not.
    case unknown

    /// `nil` where only the terminal can help.
    var remedy: RemovalRemedy? {
        switch self {
        case .refused, .inTrash, .unknown: .worktrees
        case .blocked(let problem, _):
            switch problem {
            case .changes(files: 0, untracked: _): .check
            case .changes: .review
            case .terminals, .terminalsUnknown: .area
            case .gone: .worktrees
            case .git(.gitBusy), .git(.needsPrograms), .git(.conditionalSettings), .git(.filesMissing): nil
            case .git: .worktrees
            case .inUse, .operationUnderway, .hiddenFiles, .mainWorktree, .projectWorktree, .locked, .detached, .linked,
                 .hasSubmodule, .extraRecord, .hasRepository, .hasDisk, .tooManyIgnored, .tooManyFiles: nil
            }
        }
    }
}

/// What the second button of the question does. The first one leaves everything as it is.
enum RemovalRemedy {
    /// Both show the folder. The files are of Git, or Git does not have them.
    case review, check
    case area
    case worktrees

    fileprivate var button: String {
        switch self {
        case .review: "Revisar arquivos"
        case .check: "Conferir arquivos"
        case .area: "Mostrar área"
        case .worktrees: "Ver worktrees"
        }
    }
}

extension DialogContent {
    private static func short(_ name: String, to letters: Int = Metrics.Dialog.nameLetters) -> String {
        truncateMiddle(WorktreePresentation.cleanBranch(name), to: letters)
    }

    /// Before it leaves. `RemovalListView` shows the same, with the files that Git ignores.
    static func removal(ofBranch branch: String) -> DialogContent {
        DialogContent(
            layout: .removal, title: "Remover \(short(branch))?", spokenTitle: "Remover \(WorktreePresentation.cleanBranch(branch))?",
            text: "A pasta está sem alterações pendentes.",
            secondary: "Não há terminais ativos nesta área.\nSó a pasta será removida. A branch fica no Git.",
            buttons: [
                Button(title: "Voltar", width: Metrics.Dialog.locateBackWidth),
                Button(title: "Remover área", style: .destructive, width: Metrics.Dialog.locateWidth),
            ]
        )
    }

    /// The worktree is still there, or part of it.
    static func notRemoved(_ failure: RemovalFailure) -> DialogContent {
        typealias D = Metrics.Dialog
        func content(_ title: String, _ text: String, _ secondary: String = "", layout: Layout = .worktree) -> DialogContent {
            let (back, other) = layout == .worktree ? (D.alertBackWidth, D.alertPrimaryWidth) : (D.locateBackWidth, D.locateWidth)
            return DialogContent(
                layout: layout, title: title, text: text, secondary: secondary,
                buttons: [Button(title: "Voltar", width: back)]
                    + [failure.remedy.map { Button(title: $0.button, style: .primary, width: other) }].compactMap(\.self)
            )
        }
        func notRemoved(_ text: String, _ secondary: String = "") -> DialogContent {
            content("A pasta não foi removida", text, secondary)
        }
        let again = "Confira o estado da área antes de tentar novamente."

        let problem: RemovalProblem, name: String
        switch failure {
        case .blocked(let found, let branch): (problem, name) = (found, branch)
        case .refused: return notRemoved("O macOS recusou a alteração da pasta de destino.", again)
        case .inTrash: return content("A remoção não terminou", "A pasta está na Lixeira, mas o Git não concluiu a remoção.")
        case .unknown:
            return content(
                "Remoção não confirmada", "Não foi possível saber se a pasta foi removida.",
                "Confira as worktrees antes de tentar novamente."
            )
        }
        switch problem {
        case .changes(files: 0, let untracked):
            return untracked == 1
                ? content(
                    "Arquivos não rastreados", "Existe um arquivo fora do controle de versão.",
                    "A remoção fica bloqueada para preservar o arquivo."
                )
                : content(
                    "Arquivos não rastreados", "Existem \(count(untracked)) arquivos fora do controle de versão.",
                    "A remoção fica bloqueada para preservar os arquivos."
                )
        case .changes(let files, let untracked):
            let what = files + untracked == 1 ? "o arquivo" : "os \(files + untracked) arquivos"
            return content(
                "Preservar alterações", "\(short(name, to: D.pathLetters)) tem mudanças sem commit.",
                "Revise \(what) antes de remover esta worktree. A pasta será mantida.", layout: .occupied
            )
        case .terminals(let terminals):
            return content(
                "Área em uso",
                terminals == 1
                    ? "Há um terminal ativo em \(short(name))." : "Há \(count(terminals)) terminais ativos em \(short(name)).",
                "A worktree foi mantida e os comandos continuam."
            )
        case .terminalsUnknown:
            return content("Área em uso", "Não foi possível confirmar se há terminais ativos em \(short(name)).")
        case .inUse: return content("Área em uso", "Um programa aberto usa a pasta desta worktree.")
        case .operationUnderway:
            return notRemoved(
                "Há uma operação do Git em andamento nesta worktree.",
                "Conclua ou cancele a operação pelo terminal antes de remover."
            )
        case .hiddenFiles: return notRemoved("O Git não mostra todos os arquivos desta worktree. Remova pelo terminal.")
        case .mainWorktree: return notRemoved("Esta é a worktree principal do repositório.")
        case .projectWorktree: return notRemoved("Um projeto do Nexo usa a pasta desta worktree.")
        case .locked: return notRemoved("Esta worktree está travada no Git. Destrave pelo terminal antes de remover.")
        case .detached:
            return notRemoved("Esta worktree não tem branch ativa. Crie uma branch para guardar os commits antes de remover.")
        case .gone: return notRemoved("A pasta desta worktree não está mais no lugar.")
        case .linked: return notRemoved("O caminho desta worktree passa por um link. Remova pelo terminal.")
        case .hasSubmodule: return notRemoved("Esta worktree tem submódulos do Git. Remova pelo terminal.")
        case .extraRecord:
            return notRemoved("O Git guarda nesta worktree dados que o Nexo não sabe preservar. Remova pelo terminal.")
        case .hasRepository: return notRemoved("Há outro repositório dentro desta worktree. Remova pelo terminal.")
        case .hasDisk: return notRemoved("Há outro disco nesta pasta. Remova pelo terminal.")
        case .tooManyIgnored:
            return notRemoved("Esta worktree tem arquivos ignorados demais para listar. Remova pelo terminal.")
        case .tooManyFiles: return notRemoved("Esta worktree tem arquivos demais para conferir. Remova pelo terminal.")
        case .git(let problem):
            switch problem {
            case .gitBusy:
                return content(
                    "Git ocupado", "Outra operação está usando este repositório.", "Aguarde a conclusão antes de tentar novamente."
                )
            case .needsPrograms:
                return notRemoved("Este projeto usa programas do Git, como o LFS. Remova a worktree pelo terminal.")
            case .conditionalSettings:
                return notRemoved("A configuração do repositório muda conforme a pasta. Remova a worktree pelo terminal.")
            case .filesMissing:
                return notRemoved("Faltam arquivos do repositório neste Mac. Remova a worktree pelo terminal.")
            case .tooSlow: return notRemoved("A conferência da pasta demorou demais.", again)
            case .denied, .folderDenied: return notRemoved("O macOS não permitiu conferir a pasta desta worktree.", again)
            case .blankName, .invalidName, .branchExists, .nameConflict, .branchMissing, .branchInUse, .folderInvalid,
                 .folderOccupied, .noSpace, .interrupted, .other:
                return notRemoved("O Git não concluiu a conferência desta worktree.", again)
            }
        }
    }

    /// In words, as in the design, while they are short.
    private static func count(_ number: Int) -> String {
        let words = ["dois", "três", "quatro", "cinco", "seis", "sete", "oito", "nove", "dez"]
        return words.indices.contains(number - 2) ? words[number - 2] : "\(number)"
    }
}
