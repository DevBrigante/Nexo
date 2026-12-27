import AppKit
import NexoCanvas
import NexoProtocol

/// Why a folder does not open, in the words of the person.
enum FolderProblem: Equatable {
    /// The one of a project is not where it was, or does not answer.
    case moved
    /// The same, with the project on the screen.
    case gone
    case volumeMissing
    case denied
    /// The one chosen for a project belongs to another.
    case otherProject
    /// Git did not tell whether the one chosen belongs to the project.
    case unconfirmed
    /// The one chosen is no longer there, or does not answer.
    case cannotOpen

    /// `nil` when the folder is there.
    init?(_ report: FolderReport) {
        switch report {
        case .ready: return nil
        case .missing, .notResponding: self = .moved
        case .volumeMissing: self = .volumeMissing
        case .denied: self = .denied
        }
    }

    /// `project` is its name. `folder` is the one with the problem.
    @MainActor
    func dialog(project: String, folder: String, home: String) -> DialogContent {
        let project = CleanName.clean(project)
        let path = truncateMiddle(
            CleanName.withoutControls(TerminalFrameView.abbreviate(folder, home: home)), to: Metrics.Dialog.pathLetters
        )
        func content(
            _ title: String, _ lines: [String], _ confirm: String, _ layout: DialogContent.Layout = .folder,
            _ widths: (back: CGFloat, confirm: CGFloat) = (Metrics.Dialog.alertBackWidth, Metrics.Dialog.alertPrimaryWidth)
        ) -> DialogContent {
            DialogContent(
                layout: layout, title: title, text: lines[0], secondary: lines.count > 1 ? lines[1] : "",
                note: lines.count > 2 ? lines[2] : nil,
                buttons: [
                    .init(title: "Voltar", width: widths.back), .init(title: confirm, style: .primary, width: widths.confirm),
                ]
            )
        }
        switch self {
        case .moved:
            return content("Localizar \(project)", [
                path, "A pasta mudou de lugar ou está indisponível.", "O layout salvo ficará intacto.",
            ], "Localizar pasta…", .locate, (Metrics.Dialog.locateBackWidth, Metrics.Dialog.locateWidth))
        case .gone:
            return content("A pasta não existe mais", ["As posições continuam salvas.", path], "Localizar pasta…")
        case .volumeMissing:
            return content("Disco desconectado", [
                // A long name would push what comes after it out of the last line.
                "O projeto \(truncateMiddle(project, to: Metrics.Dialog.nameLetters)) está em um volume externo.",
                "Conecte o disco ou localize a pasta em outro lugar.",
            ], "Localizar pasta…")
        case .denied:
            return content("Sem acesso à pasta", [
                "O macOS não permitiu ler a pasta \(CleanName.clean(Workspace.name(of: folder))).",
                "Selecione uma pasta a que você tenha acesso.",
            ], "Escolher pasta…")
        case .otherProject, .unconfirmed:
            return content("Esta pasta é de outro projeto", [
                self == .otherProject
                    ? "A pasta escolhida não corresponde a \(project)."
                    : "Não foi possível confirmar que esta pasta é de \(project).",
                "O vínculo original e o layout continuam intactos.",
            ], "Escolher outra pasta")
        case .cannotOpen:
            return content(
                "Não foi possível abrir a pasta", ["A pasta mudou de lugar ou está indisponível."], "Escolher pasta…"
            )
        }
    }
}
