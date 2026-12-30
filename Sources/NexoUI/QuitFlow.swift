import NexoProtocol

/// What happens between asking to leave and leaving. Nothing ends without being saved, and nothing goes on running unseen,
/// unless the person says so.
@MainActor
struct QuitFlow {
    enum EndResult: Equatable {
        case ended
        case busy([RunningProgram])
        case notSaved
        case silent
        /// There is no service to end, or it is not ours to end.
        case noService
    }

    enum Question: Equatable {
        case running([RunningProgram])
        case layoutNotSaved
        case textNotSaved
        case notesNotSaved
        case silentService
    }

    enum Answer {
        case cancel, endAll, leaveRunning, retry, leaveWithoutSaving, leaveAnyway
    }

    /// False when it could not be saved.
    var saveLayout: () -> Bool
    /// Ends the shells and the service, unless a program is running in a terminal that is not in `confirmed`.
    var end: (_ confirmed: [TerminalID], _ saving: Bool) async -> EndResult
    var ask: (Question) async -> Answer
    /// The same as `saveLayout`, of what the person wrote in the notes. They take nothing else from here on, unless the person
    /// stays: what is on the disk now is all that there will be when `end` comes back.
    var saveNotes: () -> Bool = { true }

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

        var confirmed: [TerminalID] = []
        while true {
            switch await end(confirmed, saving) {
            case .ended, .noService: return true
            case .busy(let programs):
                switch await ask(.running(programs)) {
                case .endAll: confirmed = programs.map(\.id)
                case .leaveRunning: return true
                default: return false
                }
            case .notSaved:
                switch await ask(.textNotSaved) {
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
        case .layoutNotSaved, .textNotSaved, .notesNotSaved: [.cancel, .leaveWithoutSaving, .retry]
        case .silentService: [.cancel, .leaveAnyway]
        }
    }
}
