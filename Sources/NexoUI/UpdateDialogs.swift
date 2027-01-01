import AppKit
import NexoUpdate

extension DialogContent {
    @MainActor
    static func update(
        _ state: UpdateFlow.State, current: String, folder: String, home: String, busy: Bool
    ) -> DialogContent? {
        typealias B = DialogContent.Button
        typealias D = Metrics.Dialog
        typealias U = Metrics.Update
        let later = B(title: "Depois", width: D.minButtonWidth)
        let retry = B(title: "Tentar de novo", style: .primary, width: D.saveRetryWidth)
        switch state {
        case .ask:
            return DialogContent(
                title: "Buscar atualizações automaticamente?",
                text: "Para isso, o Nexo acessa a internet.",
                secondary: "Ele avisa quando há versão nova e só instala se você pedir.",
                note: "Você também pode buscar pelo menu Nexo, quando quiser.",
                buttons: [B(title: "Só pelo menu", width: U.menuOnly),
                          B(title: "Buscar automaticamente", style: .primary, width: U.automatic)]
            )
        case .found(let offer):
            return DialogContent(
                updateBody: .found(notes: offer.release.notes, busy: busy),
                title: "Nexo \(offer.release.version) disponível", text: "Você usa a versão \(current).",
                secondary: "O Nexo fecha para instalar. Os terminais voltam no mesmo lugar, com o texto anterior.",
                secondaryLeadIn: "O Nexo fecha para instalar.",
                note: "Se ele não abrir de novo, abra pela pasta \(folder).",
                buttons: [later, B(title: "Atualizar", style: .primary, width: D.alertBackWidth)]
            )
        case .confirm(_, let loss):
            let programs = ProgramList.items(loss.programs, loss.chats, home: home)
            let places = loss.conflicts.map(\.branch).formatted(.list(type: .and).locale(Locale(identifier: "pt_BR")))
            let end = !programs.isEmpty
            let action = end ? "Encerrar tudo e atualizar" : "Descartar e atualizar"
            let warning = end && !places.isEmpty ? "Também se perdem as escolhas nos conflitos de \(places)." : nil
            return DialogContent(
                updateBody: .loss(warning: warning), title: action + "?",
                text: end ? ProgramList.heading(count: loss.programs.count, chats: loss.chats.count) : "Há conflitos sem salvar em \(places).",
                textLines: D.explanationLines, programs: programs,
                secondary: "Depois mantém tudo como está. Para atualizar, use o menu Nexo.", secondaryLeadIn: "Depois",
                note: end
                    ? "\(action) interrompe \(ProgramList.what(loss.programs.count, chats: loss.chats.count)). " + (loss.programs.isEmpty
                        ? "As conversas continuam guardadas. Nada roda de novo sozinho."
                        : "Os terminais voltam com o texto anterior, prontos para novos comandos. Nada roda de novo sozinho.")
                    : "Descartar e atualizar perde as escolhas feitas nesses conflitos. Os terminais voltam no mesmo lugar, com o texto anterior.",
                noteLeadIn: action,
                buttons: [later, B(title: action, style: .destructive, width: end ? U.endAll : U.discard)]
            )
        case .notSaved(_, let noSpace), .chatNotSaved(_, let noSpace):
            let what = if case .chatNotSaved = state { "os chats" } else { "os terminais" }
            return DialogContent(
                title: "Não foi possível salvar \(what)", text: "A atualização parou, e nada foi encerrado.",
                secondary: noSpace ? "Libere espaço e tente de novo." : "Tente de novo.",
                buttons: [B(title: "Voltar", width: D.alertBackWidth), retry]
            )
        case .details(let offer, let failure):
            let title: String, help: String
            var text = "O Nexo continua na versão \(current)."
            switch failure {
            case .interrupted:
                title = "O download foi interrompido"
                help = "Confira a internet e tente de novo."
            case .badPackage:
                title = "O pacote não passou na conferência"
                text = "Nada foi instalado. " + text
                help = "O arquivo não é o esperado e foi descartado."
            case .noSpace:
                title = "Falta espaço para atualizar"
                help = "Libere espaço neste Mac e tente de novo."
            case .noAccess:
                title = "Sem permissão para atualizar o Nexo"
                help = "Sua conta não pode trocar o app na pasta \(folder). Peça a quem administra este Mac."
            case .installation:
                title = "O Nexo \(offer.release.version) não foi instalado"
                help = "Tente de novo."
            }
            return DialogContent(
                title: title, text: text, secondary: help, buttons: [B(title: "Agora não", width: D.alertBackWidth), retry]
            )
        default: return nil
        }
    }
}
