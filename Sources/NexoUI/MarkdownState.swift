import Foundation
import NexoCanvas
import NexoProtocol
import NexoStorage

/// Where a Markdown file is between the screen and the disk, and what to say of it.
struct MarkdownState: Equatable {
    var note = MarkdownNote()
    var isSaving = false
    /// The disk of Nexo did not take the draft either.
    var isDraftMissing = false
    /// The ones that Nexo wrote before did not come yet, and until then this file is not read.
    var areDraftsUnread = false

    /// Why there is no text to show. Empty while it is on its way.
    var reason: String {
        if areDraftsUnread { return "O Mac não deixou ler os rascunhos do Nexo. O arquivo não foi alterado." }
        return switch note.trouble {
        case .missing: "O arquivo não foi encontrado. Ele pode ter sido movido ou excluído."
        case .denied: "O arquivo está em uma pasta sem permissão de leitura."
        case .tooLarge: "O arquivo tem mais de 1 MB. O Nexo abre notas de até 1 MB."
        case .notText: "O arquivo não é um texto em UTF-8. Nada foi alterado."
        case .unreadable: "O Mac não conseguiu ler o arquivo. Nada foi alterado."
        case nil: ""
        }
    }

    enum Tone { case saved, waiting, warning, error }

    /// What the person may do about it.
    enum Action: Equatable {
        case saveCopy, compare, locate

        var title: String {
            switch self {
            case .saveCopy: "Salvar uma cópia…"
            case .compare: "Comparar versões"
            case .locate: "Localizar arquivo…"
            }
        }
    }

    struct Status: Equatable {
        var text: String
        var tone: Tone
        var action: Action?
    }

    /// Under the text, in a card of its own.
    var status: Status {
        let kept = isDraftMissing ? "Libere espaço e tente de novo." : "O rascunho foi mantido neste Mac."
        switch note.trouble {
        case .missing: return Status(text: "O arquivo foi movido ou excluído.", tone: .warning, action: .locate)
        case .denied: return Status(text: "Sem permissão para ler este arquivo.", tone: .warning, action: .locate)
        case .tooLarge, .notText, .unreadable:
            guard note.text != nil else { return Status(text: "", tone: .waiting) }
            return Status(text: "O arquivo não pode mais ser lido como nota.", tone: .warning, action: .saveCopy)
        case nil: break
        }
        if areDraftsUnread { return Status(text: "", tone: .waiting) }
        if note.text == nil { return Status(text: "Abrindo a nota…", tone: .waiting) }
        if note.conflict != nil {
            // Until the file is read there is nothing to compare with.
            guard note.other != nil else { return Status(text: "Lendo o arquivo…", tone: .waiting) }
            return Status(
                text: note.isChangedOutside ? "O arquivo foi alterado fora do Nexo." : "Há um rascunho que não foi salvo.",
                tone: .warning, action: .compare
            )
        }
        if note.isEdited, let failure = note.failure {
            return switch failure {
            case .readOnly:
                Status(text: "Sem permissão para editar este arquivo.", tone: .warning, action: .saveCopy)
            case .noSpace: Status(text: "Sem espaço. \(kept)", tone: .error, action: .saveCopy)
            case .failed: Status(text: "Não foi possível salvar. \(kept)", tone: .error, action: .saveCopy)
            }
        }
        if note.isReadOnly { return Status(text: "Sem permissão para editar este arquivo.", tone: .warning, action: .saveCopy) }
        if isSaving || note.isEdited { return Status(text: "Salvando alterações…", tone: .waiting) }
        return Status(text: note.wasUpdated ? "Atualizado do disco agora" : "Salvo neste Mac", tone: .saved)
    }

    /// While the person does not decide or put it right.
    func notice(_ id: UUID, name: String) -> MarkdownNotice? {
        let isRestored = if case .restored? = note.conflict { true } else { false }
        if note.isEdited, isDraftMissing { return .draftNotSaved(id, name) }
        switch note.trouble {
        case .missing: return .missing(id, name)
        case .denied: return .denied(id, name)
        case .tooLarge, .notText, .unreadable: if note.isEdited { return .stopped(id, name) }
        case nil:
            if isRestored { return note.other == nil ? nil : .draftFound(id, name) }
            if note.conflict != nil { return .changed(id, name) }
            if note.isEdited, let failure = note.failure { return failure == .readOnly ? .readOnly(id, name) : .notSaved(id, name) }
        }
        return nil
    }
}

@MainActor
extension MarkdownDocument {
    var state: MarkdownState { MarkdownState(note: note, isSaving: isSaving, isDraftMissing: isDraftMissing) }
}

/// What the canvas has to say about the Markdown files. The ones with an id are about that note.
enum MarkdownNotice: Equatable, Sendable {
    /// Until the person decides, or the disk changes.
    case changed(UUID, String), draftFound(UUID, String), missing(UUID, String), denied(UUID, String)
    case readOnly(UUID, String), notSaved(UUID, String), stopped(UUID, String), draftNotSaved(UUID, String)
    /// How many drafts say nothing to this Nexo.
    case draftsLost(Int)
    case draftsUnreadable
    /// Just now, by the person.
    case alreadyOpen(UUID, String)
    case renamed(UUID), located(UUID)
    case removed(String)
    /// With the whole path of the copy.
    case draftCopied(String), copied(String)
    case notOpened(String, MarkdownNote.Trouble)
    case notRemoved(String)
    case full
    case linkNotOpened

    func text(short: (String) -> String) -> String {
        switch self {
        case .changed(_, let name): "\(short(name)) foi alterado fora do Nexo."
        case .draftFound(_, let name): "Há um rascunho de \(short(name)) que não foi salvo."
        case .missing(_, let name): "\(short(name)) foi movido ou excluído."
        case .denied(_, let name): "Sem permissão para ler \(short(name))."
        case .readOnly(_, let name): "Sem permissão para editar \(short(name)). O rascunho foi mantido."
        case .notSaved(_, let name): "Não foi possível salvar \(short(name)). O rascunho foi mantido."
        case .stopped(_, let name): "\(short(name)) não pode mais ser lido. O rascunho foi mantido."
        case .draftNotSaved(_, let name): "Não foi possível guardar o rascunho de \(short(name)) neste Mac."
        case .draftsLost(1): "Não foi possível ler um rascunho. Ele foi preservado."
        case .draftsLost(let count): "Não foi possível ler \(count) rascunhos. Eles foram preservados."
        case .draftsUnreadable: "O Mac não deixou ler os rascunhos. Nada foi apagado."
        case .alreadyOpen(_, let name): "\(short(name)) já está no canvas."
        case .renamed: "Nota renomeada."
        case .located: "Arquivo localizado."
        case .removed(let name): "\(short(name)) saiu do canvas. O arquivo foi mantido."
        case .draftCopied(let path): "Rascunho salvo em \(short(Self.name(path)))."
        case .copied(let path): "Cópia salva em \(short(Self.name(path)))."
        case .notOpened(let name, .missing): "\(short(name)) não foi encontrado."
        case .notOpened(let name, .denied): "Sem permissão para ler \(short(name))."
        case .notOpened(let name, .tooLarge): "\(short(name)) tem mais de 1 MB, o limite de uma nota."
        case .notOpened(let name, .notText): "\(short(name)) não é um texto em UTF-8."
        case .notOpened(let name, .unreadable): "O Mac não conseguiu ler \(short(name))."
        case .notRemoved(let name): "\(short(name)) ainda não foi salvo e continua no canvas."
        case .full: "Este arquivo chegou ao limite de 1 MB. O texto novo não entrou."
        case .linkNotOpened: "O Mac não abriu este endereço."
        }
    }

    private static func name(_ path: String) -> String { FileReference(path)?.name ?? path }

    var tone: CanvasNotice.Tone {
        switch self {
        case .alreadyOpen, .renamed, .located, .removed, .draftCopied, .copied: .neutral
        case .changed, .draftFound, .missing, .denied, .readOnly, .stopped, .notOpened, .notRemoved, .full, .linkNotOpened: .warning
        case .notSaved, .draftNotSaved, .draftsLost, .draftsUnreadable: .error
        }
    }

    var action: String? {
        switch self {
        case .changed: "Comparar"
        case .draftFound: "Revisar rascunho"
        case .missing, .denied: "Localizar…"
        case .readOnly, .notSaved, .stopped, .renamed: "Ver nota"
        case .alreadyOpen: "Mostrar nota"
        case .draftNotSaved, .draftsUnreadable: "Tentar de novo"
        case .draftsLost: "Voltar"
        case .removed: "Desfazer"
        case .draftCopied, .copied: "Ver arquivos"
        case .located, .notOpened, .notRemoved, .full, .linkNotOpened: nil
        }
    }

    /// It stays until something is another way, and `MarkdownFlow` takes it away.
    var isOfState: Bool {
        switch self {
        case .changed, .draftFound, .missing, .denied, .readOnly, .notSaved, .stopped, .draftNotSaved: true
        default: false
        }
    }

    /// The person has only this to bring it back.
    var isOffer: Bool { if case .removed = self { true } else { false } }
}

/// What a card says when the disk refuses a name or a copy.
enum MarkdownProblem {
    static let taken = "Já existe uma nota com esse nome."

    static func text(_ problem: MarkdownName.Problem) -> String {
        switch problem {
        case .empty: "Digite um nome para a nota."
        case .slash: "Use um nome sem barras."
        case .invalid: "Este nome não pode ser usado."
        }
    }

    static func text(_ problem: UserFile.Problem) -> String {
        switch problem {
        case .taken: taken
        case .badName: "Este nome não pode ser usado."
        case .missing: "A pasta ou o arquivo não foi encontrado."
        case .denied, .readOnly: "Sem permissão para gravar nesta pasta."
        case .noSpace: "Falta espaço neste Mac."
        case .tooLarge, .changed, .failed: "Não foi possível gravar. Tente de novo."
        }
    }

    /// For the second line of a file in the list.
    static func modified(_ date: Date, now: Date, in zone: TimeZone) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        // One written by a Mac with another clock may be of later than now.
        if minutes < 1 { return "Alterado agora" }
        if minutes < 60 { return "Alterado há \(minutes) min" }
        if minutes < 24 * 60 { return "Alterado há \(minutes / 60) h" }
        let day = WallTime(date, in: zone), days = day.days(to: WallTime(now, in: zone))
        if days <= 1 { return "Alterado ontem" }
        return days < 7 ? "Alterado há \(days) dias" : "Alterado em \(day.day)/\(day.month)/\(day.year)"
    }
}
