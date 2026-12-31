import AppKit
import NexoProtocol

extension WorktreePresentation {
    /// Keep the surrounding words intact when the branch needs shortening.
    @MainActor
    static func fittingBranch(_ branch: String, between prefix: String, and suffix: String, width: CGFloat, font: NSFont) -> String {
        let name = cleanBranch(branch), whole = prefix + name + suffix
        // Rounding the words and the name separately can cost a point even when the whole label fits.
        if (whole as NSString).size(withAttributes: [.font: font]).width.rounded(.up) <= width { return whole }
        let words = ((prefix + suffix) as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        return prefix + fitMiddle(name, width: width - words, font: font) + suffix
    }
}

/// What the comparison says below the changes.
struct DestinationNote: Equatable {
    let status: WorktreeDiffHeader.SourceStatus
    let target: String

    private static let start = "O destino é "

    /// After the branch. `nil` when the note is not about it.
    private var rest: String? {
        switch status {
        case .clean: "A worktree será mantida."
        case .dirty: "Alterações sem commit não aparecem aqui."
        case .unknown: nil
        }
    }

    /// In one line, with the whole name.
    var whole: String {
        rest.map { "\(Self.start)\(target). \($0)" } ?? "Não foi possível conferir alterações sem commit."
    }

    /// Only the branch gives way, in the middle. When that is not enough, there are two lines.
    @MainActor
    func lines(width: CGFloat, font: NSFont) -> [String] {
        func measure(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        }
        guard let rest, measure(whole) > width else { return [whole] }
        func fitting(_ end: String) -> String {
            WorktreePresentation.fittingBranch(target, between: Self.start, and: end, width: width, font: font)
        }
        let end = ". " + rest
        return width - measure(Self.start + end) >= Metrics.Diff.noteBranchWidth ? [fitting(end)] : [fitting("."), rest]
    }
}

/// How much of `room` each of two names gets. The one that needs less than half leaves the rest to the other.
func share(_ room: CGFloat, _ first: CGFloat, _ second: CGFloat) -> (first: CGFloat, second: CGFloat) {
    let half = (max(0, room) / 2).rounded(.down), width = min(first, max(half, room - second))
    return (width, min(second, max(0, room) - width))
}

extension DialogContent {
    static let abortIntegration = DialogContent(
        layout: .worktree, title: "Abortar integração?", text: "A resolução em andamento será descartada.",
        secondary: "Os commits das duas branches serão mantidos.",
        buttons: [
            Button(title: "Voltar", width: Metrics.Dialog.alertBackWidth),
            Button(title: "Abortar integração", style: .primary, width: Metrics.Dialog.alertPrimaryWidth),
        ]
    )

    /// Before the end of an integration that had conflicts.
    @MainActor
    static func resolved(source: String, target: String) -> DialogContent {
        typealias D = Metrics.Dialog
        let source = WorktreePresentation.cleanBranch(source), target = WorktreePresentation.cleanBranch(target)
        typealias M = Metrics.Modal
        // A line has less room in a low window, and the title in the others.
        let width = M.locateWidth, arrow = " → ", font = M.compact.textFont
        func measure(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        }
        let room = share(width - M.compact.margin * 2 - measure(arrow), measure(source), measure(target))
        return DialogContent(
            layout: .occupied,
            title: WorktreePresentation.fittingBranch(
                target, between: "Integrar em ", and: "?", width: M.regular.titleRoom(inCard: width), font: M.regular.titleFont
            ),
            spokenTitle: "Integrar em \(target)?",
            text: fitMiddle(source, width: room.first, font: font) + arrow + fitMiddle(target, width: room.second, font: font),
            spokenText: "\(source) para \(target)",
            secondary: "Os conflitos foram resolvidos. A worktree continuará disponível após a integração.",
            buttons: [
                Button(title: "Voltar", width: D.locateBackWidth),
                Button(title: "Concluir", style: .primary, width: D.locateWidth),
            ]
        )
    }

    @MainActor
    static func branchChanged(_ branch: String) -> DialogContent {
        typealias D = Metrics.Dialog
        let title = WorktreePresentation.fittingBranch(
            branch, between: "A branch ", and: " mudou",
            width: Metrics.Modal.regular.titleRoom(inCard: Metrics.Modal.questionWidth), font: Metrics.Modal.regular.titleFont
        )
        return DialogContent(
            layout: .worktree, title: title, spokenTitle: "A branch \(WorktreePresentation.cleanBranch(branch)) mudou",
            text: "Outro commit entrou após a última comparação.",
            secondary: "Revise o novo diff antes de integrar.",
            buttons: [
                Button(title: "Voltar", width: D.alertBackWidth),
                Button(title: "Comparar de novo", style: .primary, width: D.alertPrimaryWidth),
            ]
        )
    }

    @MainActor
    static func integrationProblem(_ problem: IntegrationProblem, target: String) -> DialogContent {
        typealias D = Metrics.Dialog
        func content(
            _ text: String, _ secondary: String = "Nada foi alterado.", title: String = "A integração não foi feita"
        ) -> DialogContent {
            DialogContent(
                layout: .worktree, title: title, text: text, secondary: secondary,
                buttons: [Button(title: "Voltar", width: D.alertBackWidth)]
            )
        }

        switch problem {
        case .notRepository, .sourceMissing: return content("A pasta desta worktree não está disponível.")
        case .branchMissing: return content("Uma das branches não existe mais.")
        case .sameBranch: return content("A origem e o destino são a mesma branch.")
        case .detachedHead: return content("Esta worktree não está mais na branch comparada.")
        case .nothingToMerge: return content("O destino já tem todas estas alterações.")
        case .unrelatedHistories: return content("As duas branches não têm um histórico em comum.")
        case .unsupportedConflict:
            return content("Este conflito não pode ser resolvido aqui.", "Nada foi alterado. Resolva pelo terminal.")
        case .wouldOverwrite:
            return content("Um arquivo da pasta de destino seria substituído.", "Mova o arquivo e tente de novo.")
        case .sourceDirty: return content("Esta worktree tem alterações sem commit.", "Faça o commit antes de integrar.")
        case .targetDirty: return content("O destino tem alterações sem commit.", "Faça o commit antes de integrar.")
        case .targetBusy: return content("O destino está no meio de outra operação do Git.")
        case .targetPartial: return content("A pasta do destino não tem todos os arquivos.", "Integre pelo terminal.")
        case .targetTerminalRunning:
            return content("Há um programa em execução no destino.", "Encerre o programa e tente de novo.")
        case .targetOpenTwice: return content("O destino está aberto em mais de uma worktree.")
        case .targetMissing: return content("A pasta do destino não está disponível.")
        case .missingIdentity: return content("O Git não sabe seu nome e e-mail.", "Configure o Git pelo terminal.")
        case .signatureRequired: return content("O repositório exige commits assinados.", "Integre pelo terminal.")
        case .needsPrograms: return content("Este projeto usa programas do Git, como o LFS.", "Integre pelo terminal.")
        case .conditionalSettings:
            return content("A configuração do repositório muda conforme a pasta.", "Integre pelo terminal.")
        case .partialClone, .filesMissing: return content("Faltam arquivos do repositório neste Mac.", "Integre pelo terminal.")
        case .unsupportedStorage: return content("O formato deste repositório não é aceito aqui.", "Integre pelo terminal.")
        case .gitTooOld: return content("O Git deste Mac é antigo para integrar aqui.", "Integre pelo terminal.")
        case .tooLarge: return content("Há arquivos demais para integrar aqui.", "Integre pelo terminal.")
        case .gitBusy: return content(gitBusyText, gitBusySecondary, title: "Git ocupado")
        case .noSpace: return content("Não há espaço para integrar.", title: "Espaço insuficiente")
        case .noAccess: return content("O macOS recusou o acesso à pasta.")
        case .timedOut: return content("O Git demorou demais para responder.")
        case .cancelled: return content("A integração foi cancelada.")
        case .failed: return content("O Git não concluiu a integração.")
        case .targetUnfinished:
            return content(
                "A pasta do destino pode ter parte das alterações.", "A branch não mudou. Confira a pasta pelo terminal.",
                title: "A integração parou no meio"
            )
        case .unconfirmed:
            let whole = WorktreePresentation.cleanBranch(target)
            let measures = Metrics.Modal.compact
            let name = fitMiddle(whole, width: Metrics.Modal.questionWidth - measures.margin * 2, font: measures.textFont)
            func check(_ name: String) -> String { "Confira a branch \(name) antes de tentar de novo." }
            var result = content(
                "Não foi possível confirmar o resultado.", check(name), title: "Confira a integração"
            )
            result.spokenSecondary = check(whole)
            return result
        }
    }
}
