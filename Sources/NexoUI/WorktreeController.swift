import NexoProtocol

/// The worktrees of one project, as Git told last. They are read only when something asks: nothing watches the disk, and
/// nothing runs while nobody uses the app.
@MainActor
final class WorktreeController {
    /// `nil` until the first answer. A reading that fails does not take the place of a good list.
    private(set) var report: WorktreeReport?
    private(set) var isReading = false
    /// Something may have changed after Git started to answer.
    private var isLate = false
    /// Each answer as it came, also one that failed.
    var onAnswer: ((WorktreeReport) -> Void)?
    /// Whenever `report` or `isReading` changes.
    var onChange: (() -> Void)?

    private let connection: ServiceConnection
    private let folder: () -> String?

    /// `folder` is the one of the project, and `nil` while the project is not on the screen: then nothing is read, and an
    /// answer on its way is ignored.
    init(connection: ServiceConnection, folder: @escaping () -> String?) {
        self.connection = connection
        self.folder = folder
    }

    /// One reading at a time. What asks during one gets another after it.
    func refresh() {
        guard let folder = folder(), let client = connection.client else { return }
        guard !isReading else {
            isLate = true
            return
        }
        isReading = true
        isLate = false
        onChange?()
        Task {
            let answer = try? await client.request(.worktrees(folder: folder), as: WorktreeReport.self)
            isReading = false
            if folder == self.folder() {
                take(answer ?? .unreadable)
            } else {
                onChange?()
            }
            if isLate { refresh() }
        }
    }

    /// The folder of the project is another one.
    func forget() {
        report = nil
        onChange?()
    }

    private func take(_ answer: WorktreeReport) {
        let keepsList = if case .repository? = report { answer == .unreadable } else { false }
        if !keepsList { report = answer }
        onAnswer?(answer)
        onChange?()
    }
}
