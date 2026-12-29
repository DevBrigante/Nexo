import CoreGraphics
import NexoProtocol

extension LocalFilesProblem {
    var text: String {
        switch self {
        case .unavailable: "A branch escolhida não tem uma worktree disponível."
        case .operationUnderway: "Conclua a operação do Git e resolva os conflitos antes de copiar."
        case .unsafeIndex: "Não foi possível conferir os arquivos com segurança."
        case .tooManyFiles: "Há arquivos demais para conferir com segurança."
        case .fileTooLarge, .selectionTooLarge:
            "Escolha até \(LocalFilesPreview.selectionLimit) arquivos e \(LocalFilesPreview.totalLimit >> 20) MiB no total."
        case .reviewRequired: "A seleção precisa ser revista. Confira os arquivos novamente."
        }
    }

    /// Whether it may be gone the next time.
    fileprivate var mayPass: Bool { self == .operationUnderway || self == .reviewRequired }
}

extension LocalFilesState.Content {
    /// Why there is no list. `nil` when nobody answered.
    init(_ problem: WorktreeProblem?) {
        switch problem {
        // As when the worktree is asked for.
        case .needsPrograms?, .conditionalSettings?, .filesMissing?:
            self = .failed(DialogContent.notCreated(problem ?? .other, folder: "", home: "").text, canRetry: false)
        case .gitBusy?: self = .failed(DialogContent.notCreated(.gitBusy, folder: "", home: "").text, canRetry: true)
        case .tooSlow?: self = .failed(CopyFailure.tooSlowToRead, canRetry: true)
        case .folderInvalid?: self = .failed(FieldProblem(problem)?.text ?? "", canRetry: false)
        default: self = .failed(LocalFilesProblem.unsafeIndex.text, canRetry: true)
        }
    }

    init(_ problem: LocalFilesProblem) {
        self = .failed(problem.text, canRetry: problem.mayPass)
    }
}

/// How a worktree that was to take files with it was not made, where it is not as with any other.
enum CopyFailure: Equatable, Sendable {
    /// Nothing was written. The person has to choose again, and this is why.
    case refused(String)
    /// Some of the files may be there. The cause goes with it when it says something.
    case interrupted(cause: String?)
    /// The files are all there, and the worktree is still locked.
    case unfinished
    /// The service is gone, and so is the answer.
    case unknown

    static let tooSlowToRead = "A leitura demorou demais. Tente novamente."

    /// `nil` when it was made, and for what is told as of a worktree without files.
    init?(_ answer: LocalFilesOutcome) {
        guard case .failed(let problem, let leavesWorktree) = answer.outcome else { return nil }
        switch answer.phase {
        case .checking:
            guard let text = Self.refusal(answer.problem, problem) else { return nil }
            self = .refused(text)
        // Without a folder to look at, nobody says that there is one. A full disk has words of its own.
        case .creating where !leavesWorktree || problem == .noSpace: return nil
        case .copying where problem == .noSpace: return nil
        case .creating, .copying: self = .interrupted(cause: Self.cause(answer.problem, problem))
        case .unlocking: self = .unfinished
        }
    }

    private static func refusal(_ files: LocalFilesProblem?, _ problem: WorktreeProblem) -> String? {
        if let files { return files.text }
        switch problem {
        case .tooSlow: return tooSlowToRead
        // Only the files make the service refuse it, so the form would find nothing wrong.
        case .folderInvalid: return FieldProblem(problem)?.text
        case .denied, .noSpace, .other: return "Não foi possível iniciar a cópia. Revise a seleção."
        default: return nil
        }
    }

    private static func cause(_ files: LocalFilesProblem?, _ problem: WorktreeProblem) -> String? {
        switch files {
        case .reviewRequired?: return "A seleção precisa ser revista."
        case let files?: return files.text
        case nil: break
        }
        switch problem {
        case .denied, .gitBusy: return DialogContent.notCreated(problem, folder: "", home: "").text
        case .tooSlow: return "A cópia demorou demais."
        default: return nil
        }
    }

    /// `nil` for what the list of the files says.
    var question: DialogContent? {
        switch self {
        case .refused: nil
        case .interrupted(let cause):
            Self.question(
                "Cópia interrompida", "A cópia não terminou. A origem foi preservada.",
                [cause, "Confira a pasta parcial antes de tentar novamente."].compactMap(\.self).joined(separator: " ")
            )
        case .unfinished:
            Self.question(
                "Criação interrompida", "Não foi possível concluir a criação.", "Confira a pasta antes de tentar novamente."
            )
        // Nobody knows whether there is a folder to show.
        case .unknown:
            Self.question(
                WorktreePresentation.createTitle, "Não foi possível confirmar a criação.",
                "Confira as worktrees antes de tentar novamente.", hasFolder: false
            )
        }
    }

    private static func question(_ title: String, _ text: String, _ secondary: String, hasFolder: Bool = true) -> DialogContent {
        typealias D = Metrics.Dialog
        var buttons = [DialogContent.Button(title: "Voltar", width: D.alertBackWidth)]
        if hasFolder { buttons.append(.init(title: WorktreeRemedy.reveal.button, style: .primary, width: D.alertPrimaryWidth)) }
        return DialogContent(layout: .worktree, title: title, text: text, secondary: secondary, buttons: buttons)
    }
}
