import AppKit
import NexoProtocol

extension WorktreePresentation {
    /// Keep the surrounding words intact when the branch needs shortening.
    @MainActor
    static func fittingBranch(_ branch: String, between prefix: String, and suffix: String, width: CGFloat, font: NSFont) -> String {
        let words = ((prefix + suffix) as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        return prefix + fitMiddle(cleanBranch(branch), width: width - words, font: font) + suffix
    }
}

extension DialogContent {
    @MainActor
    static func branchChanged(_ branch: String) -> DialogContent {
        typealias D = Metrics.Dialog
        let title = WorktreePresentation.fittingBranch(
            branch, between: "A branch ", and: " mudou",
            width: D.Shape.folder.size.width - D.margin - D.titleToEdge, font: Fonts.formTitle
        )
        return DialogContent(
            layout: .worktree, title: title, text: "Outro commit entrou após a última comparação.",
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
        case .hasConflicts:
            return content("As duas branches mudaram os mesmos trechos.", "Nada foi alterado. Resolva o conflito pelo terminal.")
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
            let name = fitMiddle(
                WorktreePresentation.cleanBranch(target), width: D.Shape.folder.size.width - D.margin * 2,
                font: Fonts.secondaryText
            )
            return content(
                "Não foi possível confirmar o resultado.", "Confira a branch \(name) antes de tentar de novo.",
                title: "Confira a integração"
            )
        }
    }
}
