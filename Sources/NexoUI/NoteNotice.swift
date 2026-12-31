import NexoProtocol

/// What the canvas has to say about the notes.
enum NoteNotice: Equatable, Sendable {
    /// Just now, by the person, who may take it back.
    case removed, removedMany(Int), tasksDone(Int), reminderDone, reminderRemoved
    /// Until this time.
    case postponed(String)
    /// It left the canvas, and its file could not be read.
    case damagedRemoved
    /// These have what they had before the last thing that was written.
    case recovered(Int)
    case damaged(Int)
    /// The rest of these notes is there.
    case remindersLost(Int)
    /// The system did not let Nexo read them.
    case unreadable
    case newer
    /// They wanted to write more than fits in one.
    case full
    case notSaved
    /// Of a project that is not the one on the screen.
    case otherNotSaved(String)
    /// The Mac did not open the address.
    case linkNotOpened

    func text(short: (String) -> String) -> String {
        switch self {
        case .removed: "Nota removida do canvas."
        case .removedMany(let count): "\(count) notas removidas do canvas."
        case .tasksDone(let count): ReminderText.allDone(count)
        case .reminderDone: "Lembrete concluído."
        case .reminderRemoved: "Lembrete removido."
        case .postponed(let time): "Novo horário definido para \(time)."
        case .damagedRemoved: "Nota removida do canvas. O arquivo foi preservado."
        case .recovered(1): "Uma nota voltou como estava na gravação anterior."
        case .recovered(let count): "\(count) notas voltaram como estavam na gravação anterior."
        case .damaged(1): "Não foi possível ler uma nota. O arquivo foi preservado."
        case .damaged(let count): "Não foi possível ler \(count) notas. Os arquivos foram preservados."
        case .remindersLost(1): "Um lembrete não pôde ser lido e não vai avisar."
        case .remindersLost(let count): "\(count) lembretes não puderam ser lidos e não vão avisar."
        case .unreadable: "O Mac não deixou ler as notas. Nada foi apagado."
        case .newer: "Algumas notas são de uma versão mais nova do Nexo."
        case .full: "Esta nota chegou ao limite de 256 KB. O texto novo não entrou."
        case .notSaved: "Não foi possível salvar as notas neste Mac."
        case .otherNotSaved(let project): "Não foi possível salvar as notas de \(short(project)) neste Mac."
        case .linkNotOpened: "O Mac não abriu este endereço."
        }
    }

    var tone: CanvasNotice.Tone {
        switch self {
        case .removed, .removedMany, .tasksDone, .reminderDone, .reminderRemoved, .postponed, .damagedRemoved: .neutral
        case .recovered, .full, .linkNotOpened: .warning
        case .damaged, .remindersLost, .unreadable, .newer, .notSaved, .otherNotSaved: .error
        }
    }

    var action: String? {
        switch self {
        case .removed, .removedMany, .tasksDone, .reminderDone, .reminderRemoved: "Desfazer"
        case .postponed: "Alterar"
        case .unreadable, .notSaved, .otherNotSaved: "Tentar de novo"
        case .recovered, .damaged, .remindersLost, .newer: "Voltar"
        case .damagedRemoved, .full, .linkNotOpened: nil
        }
    }

    /// It stays until the notes are on the disk.
    var isAboutSaving: Bool {
        switch self {
        case .notSaved, .otherNotSaved: true
        default: false
        }
    }
}
