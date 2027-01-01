import NexoProtocol

/// What happens between asking to leave and leaving. Nothing ends without being saved, and nothing goes on running unseen,
/// unless the person says so.
@MainActor
struct QuitFlow {
    enum EndResult: Equatable {
        case ended
        case busy([RunningProgram], chats: [RunningChat] = [])
        case notSaved
        case chatNotSaved
        case silent
        /// There is no service to end, or it is not ours to end.
        case noService
    }

    enum Question: Equatable {
        case running([RunningProgram], chats: [RunningChat] = [])
        case layoutNotSaved
        case textNotSaved
        case chatNotSaved
        case notesNotSaved
        /// These files did not get what the person wrote, and may still get it.
        case filesLate([String])
        /// These only get it after something that the person has to do. Until then it is in a draft.
        case filesUndecided([String])
        case silentService
    }

    /// The Markdown files without the last that the person wrote in them, by name.
    enum FilesLeft: Equatable {
        case none
        case late([String])
        case undecided([String])
        /// Not even a draft of them is on the disk.
        case lost
        /// The chat draft could not reach the service before leaving.
        case chatNotSaved
    }

    enum Answer {
        case cancel, endAll, leaveRunning, retry, leaveWithoutSaving, leaveAnyway, saveAndLeave
    }

    /// False when it could not be saved.
    var saveLayout: () -> Bool
    /// What the person agreed to end. A chat that started another turn since then is not in it.
    struct Confirmed: Equatable {
        var terminals: [TerminalID] = []
        var chats: [RunningChat.Identity] = []
    }

    /// Ends the shells, the chats and the service, unless something is running that is not in `confirmed`.
    var end: (_ confirmed: Confirmed, _ saving: Bool) async -> EndResult
    var ask: (Question) async -> Answer
    /// The same as `saveLayout`, of what the person wrote in the notes. They take nothing else from here on, unless the person
    /// stays: what is on the disk now is all that there will be when `end` comes back.
    var saveNotes: () -> Bool = { true }
    /// The same, of the Markdown files. With `isInsisting` the person knows that it may take longer.
    var saveFiles: (_ isInsisting: Bool) async -> FilesLeft = { _ in .none }

    /// True when the app may go.
    func run() async -> Bool {
        var saving = true
        while saving, !saveLayout() {
            switch await ask(.layoutNotSaved) {
            case .retry: break
            case .leaveWithoutSaving: saving = false
            default: return false
            }
        }

        // The service has nothing to do with these, and goes on saving its own.
        while !saveNotes() {
            switch await ask(.notesNotSaved) {
            case .retry: continue
            case .leaveWithoutSaving: break
            default: return false
            }
            break
        }

        var isInsisting = false
        files: while true {
            let question: Question
            switch await saveFiles(isInsisting) {
            case .none: break files
            case .late(let names): question = isInsisting ? .filesUndecided(names) : .filesLate(names)
            case .undecided(let names): question = .filesUndecided(names)
            case .lost: question = .notesNotSaved
            case .chatNotSaved: question = .chatNotSaved
            }
            switch await ask(question) {
            case .saveAndLeave, .retry: isInsisting = true
            case .leaveWithoutSaving: break files
            default: return false
            }
        }

        var confirmed = Confirmed()
        while true {
            let result = await end(confirmed, saving)
            switch result {
            case .ended, .noService: return true
            case .busy(let programs, let chats):
                switch await ask(.running(programs, chats: chats)) {
                case .endAll: confirmed = Confirmed(terminals: programs.map(\.id), chats: chats.map(\.identity))
                case .leaveRunning: return true
                default: return false
                }
            case .notSaved, .chatNotSaved:
                switch await ask(result == .notSaved ? .textNotSaved : .chatNotSaved) {
                case .retry: break
                case .leaveWithoutSaving: saving = false
                default: return false
                }
            case .silent:
                return await ask(.silentService) == .leaveAnyway
            }
        }
    }
}

extension QuitFlow.Question {
    /// In the order of the buttons.
    var answers: [QuitFlow.Answer] {
        switch self {
        case .running: [.cancel, .leaveRunning, .endAll]
        case .layoutNotSaved, .textNotSaved, .chatNotSaved, .notesNotSaved: [.cancel, .leaveWithoutSaving, .retry]
        case .filesLate: [.cancel, .saveAndLeave]
        case .filesUndecided: [.cancel, .leaveWithoutSaving]
        case .silentService: [.cancel, .leaveAnyway]
        }
    }
}
