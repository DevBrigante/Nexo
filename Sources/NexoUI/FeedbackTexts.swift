import Foundation
import NexoFeedback

/// What the form of a feedback says.
enum FeedbackTexts {
    static let kept = "O que você escreveu continua aqui."

    /// The part that stands out, and the rest.
    static func failure(_ error: FeedbackError) -> (strong: String, rest: String) {
        switch error {
        case .offline: ("Sem internet.", kept)
        case .rateLimited: ("Muitos envios seguidos.", "Tente de novo em alguns minutos. \(kept)")
        case .serverError, .notConfigured, .cancelled: ("Não foi possível enviar o feedback.", kept)
        }
    }

    static let notCaptured = "Não foi possível capturar a janela. Escolha uma imagem ou cole com ⌘V."

    /// Of a file that was refused, below its name.
    static func refusal(_ problem: PrintProblem) -> String {
        switch problem {
        case .notCaptured: notCaptured
        case .tooLarge(_, let bytes): "\(size(bytes)). O limite é \(limit)."
        case .unknownFormat: "Use uma imagem PNG, JPEG ou WebP."
        }
    }

    static let limit = "5 MB"

    /// Rounded up, so that what is over a limit never looks as if it were not.
    static func size(_ bytes: Int) -> String {
        let kilobyte = 1024, megabyte = kilobyte * kilobyte
        guard bytes >= megabyte else { return "\(max(1, (bytes + kilobyte - 1) / kilobyte)) KB" }
        let tenths = (bytes * 10 + megabyte - 1) / megabyte
        return tenths.isMultiple(of: 10) ? "\(tenths / 10) MB" : "\(tenths / 10),\(tenths % 10) MB"
    }

    static let sentLead = "Vai no envio:"

    static func sent(_ origin: FeedbackOrigin, hasPrint: Bool, isCompact: Bool) -> String {
        let system = "macOS \(origin.macOSVersion)."
        if isCompact { return "texto,\(hasPrint ? " print," : "") Nexo \(origin.appVersion) (\(origin.appBuild)) e \(system)" }
        let print = hasPrint ? " o print anexado," : ""
        return "o texto acima,\(print) versão do Nexo (\(origin.appVersion) · \(origin.appBuild)) e \(system)"
    }

    /// The picture may show what is not sent otherwise. While it is on its way there is nothing left to check.
    static func care(hasPrint: Bool, isSending: Bool, isCompact: Bool) -> String {
        guard hasPrint else {
            return isCompact ? "Arquivos, terminais e projetos não vão." : "Seus arquivos, terminais e projetos não são enviados."
        }
        let warning = "O print leva tudo o que aparece nele, inclusive terminais e pastas."
        return isSending ? warning : warning + (isCompact ? " Confira em Ver." : " Confira em Ver antes de enviar.")
    }

    /// Of a field that is near its limit, or over it.
    static func count(_ room: Int, of limit: Int, from warning: Int) -> String? {
        room <= warning ? "\(limit - room) de \(limit)" : nil
    }
}

extension DialogContent {
    /// Says only what there is to lose.
    static func discardFeedback(_ draft: FeedbackDraft) -> DialogContent {
        let text = switch (draft.hasText, draft.attachment != nil) {
        case (true, true): "O texto e o print ainda não foram enviados."
        case (false, true): "O print ainda não foi enviado."
        default: "O que você escreveu ainda não foi enviado."
        }
        return DialogContent(
            layout: .discard, title: "Descartar este feedback?", text: "", secondary: text,
            buttons: [Button(title: "Continuar escrevendo"), Button(title: "Descartar", style: .destructive)]
        )
    }
}
