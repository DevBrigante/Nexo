import NexoProtocol

/// The worktrees of one project, as Git told last. They are read only when something asks: nothing watches the disk, and
/// nothing runs while nobody uses the app. While one of them is being made, the list asks for itself from time to time.
@MainActor
final class WorktreeController {
    /// `nil` until the first answer. A reading that fails does not take the place of a good list.
    private(set) var report: WorktreeReport?
    var isReading: Bool { reading != nil }
    /// The one going on. An answer to any other is of a visit that ended or of a folder the project left, and is ignored.
    private var reading: (id: Int, client: NexoClient, isSent: Bool)?
    private var lastReading = 0
    /// Something may have changed after Git started to answer.
    private var isLate = false
    /// While a worktree of the last list is still being made.
    private var nextLook: Task<Void, Never>?
    /// Each answer as it came, also one that failed.
    var onAnswer: ((WorktreeReport) -> Void)?
    /// Whenever `report` or `isReading` changes.
    var onChange: (() -> Void)?

    private let connection: ServiceConnection
    private let folder: () -> String?
    private let interval: () -> Duration

    /// `folder` is the one of the project, and `nil` until its folder opened and the project is on the screen: then nothing
    /// is read. `interval` is between one look and the next while a worktree is being made.
    init(connection: ServiceConnection, interval: @escaping () -> Duration, folder: @escaping () -> String?) {
        self.connection = connection
        self.interval = interval
        self.folder = folder
    }

    /// One reading at a time. What asks during one gets another after it.
    func refresh() {
        guard let folder = folder(), let client = connection.client else { return }
        if let reading, reading.client === client {
            // One that is still to be sent looks after this.
            if reading.isSent { isLate = true }
            return
        }
        lastReading += 1
        let id = lastReading
        reading = (id: id, client: client, isSent: false)
        isLate = false
        nextLook?.cancel()
        onChange?()
        Task {
            // The project may have left the screen since then, and nothing else is asked of its folder.
            guard reading?.id == id else { return }
            reading?.isSent = true
            let answer = try? await client.request(.worktrees(folder: folder), as: WorktreeReport.self)
            guard reading?.id == id else { return }
            reading = nil
            take(connection.client === client ? answer ?? .unreadable : .unreadable)
            if isLate { refresh() } else { lookAgainLater() }
        }
    }

    /// Something changed for certain, and an answer that is still to come may not have it.
    func readAnew() {
        reading = nil
        refresh()
    }

    private func lookAgainLater() {
        guard case .repository(let worktrees, _)? = report, worktrees.contains(where: { $0.creation == .underway }) else { return }
        nextLook = Task { [weak self, interval] in
            try? await Task.sleep(for: interval())
            if !Task.isCancelled { self?.refresh() }
        }
    }

    /// The project left the screen. When it comes back, the answer to what was asked now would be older than the visit.
    func leave() {
        reading = nil
        isLate = false
        nextLook?.cancel()
        onChange?()
    }

    /// The folder of the project is another one.
    func forget() {
        report = nil
        leave()
    }

    private func take(_ answer: WorktreeReport) {
        let keepsList = if case .repository? = report { answer == .unreadable } else { false }
        if !keepsList { report = answer }
        onAnswer?(answer)
        onChange?()
    }
}
