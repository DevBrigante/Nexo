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
        case .layoutNotSaved, .textNotSaved: [.cancel, .leaveWithoutSaving, .retry]
        case .silentService: [.cancel, .leaveAnyway]
        }
    }
}
