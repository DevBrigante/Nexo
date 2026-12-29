import Foundation
import NexoProtocol

/// Coordinates the read-only comparison modal for one project, keeping the captured commits (`sourceCommit`, `targetCommit`)
/// and cancelling in-flight reads when closed.
@MainActor
final class WorktreeCompareController {
    weak var canvas: CanvasController?
    private(set) var view: WorktreeCompareView?
    /// Last response received for the currently open comparison, including the SHAs for future integration.
    private(set) var lastReport: WorktreeCompareReport?
    private(set) var currentRequest: WorktreeCompareRequest?
    private var reading: Task<Void, Never>?

    private let canvasView: CanvasView
    private let connection: ServiceConnection
    private let questions: QuestionBoard
    private let environment: () -> WindowEnvironment

    init(
        canvasView: CanvasView, connection: ServiceConnection, questions: QuestionBoard,
        environment: @escaping () -> WindowEnvironment
    ) {
        self.canvasView = canvasView
        self.connection = connection
        self.questions = questions
        self.environment = environment
    }

    /// Opens the comparison modal for `worktree` against `targetBranch`.
    func open(for worktree: Worktree, targetBranch: String) {
        guard let canvas, WorktreePresentation.canCompare(worktree, targetBranch: targetBranch),
              let sourceBranch = worktree.branch else { return }
        let request = WorktreeCompareRequest(
            project: canvas.workspace.folder, sourcePath: worktree.path,
            sourceBranch: sourceBranch, targetBranch: targetBranch
        )
        currentRequest = request
        lastReport = nil

        let initial = WorktreeCompareState(
            sourceBranch: WorktreePresentation.cleanBranch(sourceBranch),
            targetBranch: WorktreePresentation.cleanBranch(targetBranch),
            content: .loading
        )
        let modal = WorktreeCompareView(state: initial, theme: canvasView.theme) { [weak self] in
            self?.act($0)
        }
        modal.onAnnounce = { [weak self] in self?.environment().announce($0) }
        view = modal
        questions.show(modal) { [weak self, weak modal] in
            guard let self, view === modal else { return }
            view = nil
            stop()
        }
        guard view === modal else { return }
        environment().announce("Comparando com \(initial.targetBranch)…")
        fetch(request, for: modal)
    }

    private func stop() {
        reading?.cancel()
        reading = nil
    }

    private func act(_ action: WorktreeCompareView.Action) {
        guard let view else { return }
        switch action {
        case .close:
            questions.answer(nil)
        case .retry:
            guard let request = currentRequest else { return }
            lastReport = nil
            let loading = WorktreeCompareState(
                sourceBranch: view.state.sourceBranch, targetBranch: view.state.targetBranch, content: .loading
            )
            view.show(loading)
            environment().announce("Comparando com \(loading.targetBranch)…")
            fetch(request, for: view)
        case .selectFile(let index):
            guard case .diff(let diff, _) = view.state.content, diff.files.indices.contains(index) else { return }
            var updated = view.state
            updated.content = .diff(diff, selectedIndex: index)
            view.show(updated)
        case .revealFile(let index):
            revealFile(at: index)
        }
    }

    private func fetch(_ request: WorktreeCompareRequest, for modal: WorktreeCompareView) {
        stop()
        reading = Task { [weak self, weak modal] in
            guard let self else { return }
            guard let client = await connection.connect(), !Task.isCancelled else {
                guard let modal, self.view === modal else { return }
                self.present(.problem(.failed), in: modal)
                return
            }
            let report: WorktreeCompareReport
            do {
                report = try await client.request(
                    .compareWorktree(request), as: WorktreeCompareReport.self, isCancellable: true
                )
            } catch is CancellationError {
                return
            } catch {
                report = .problem(.failed)
            }
            guard !Task.isCancelled, let modal, self.view === modal else { return }
            self.present(report, in: modal)
        }
    }

    private func present(_ report: WorktreeCompareReport, in modal: WorktreeCompareView) {
        lastReport = report
        var next = modal.state
        switch report {
        case .diff(let diff):
            next.content = .diff(diff, selectedIndex: 0)
            modal.show(next)
            if next.isSingleBinary, let file = diff.files.first {
                environment().announce(WorktreePresentation.spokenFile(file))
            } else {
                environment().announce(WorktreePresentation.spokenModalSummary(
                    added: diff.addedLines, removed: diff.removedLines, files: diff.totalFiles
                ))
            }
        case .identical(let header):
            next.content = .identical(header)
            modal.show(next)
            environment().announce("A mesma versão nas duas branches.")
        case .problem(let problem):
            next.content = .problem(problem)
            modal.show(next)
            let copy = WorktreeCompareView.problemCopy(for: problem)
            environment().announceError("\(copy.title). \(copy.subtitle)")
        }
    }

    /// Safely reveals the file in Finder, never opening or executing it.
    private func revealFile(at index: Int) {
        guard let view, let request = currentRequest,
              case .diff(let diff, _) = view.state.content,
              diff.files.indices.contains(index) else { return }
        let file = diff.files[index]
        guard file.change != .deleted, file.rawPath == nil else { return }
        guard let target = Self.safeRevealPath(relativePath: file.path, in: request.sourcePath) else { return }
        environment().revealFolder(target)
    }

    /// Resolves `relativePath` inside `root` without allowing path traversal or symlinks escaping the worktree.
    static func safeRevealPath(relativePath: String, in root: String) -> String? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.utf8.contains(0) else { return nil }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        let rootURL = URL(filePath: root).resolvingSymlinksInPath().standardized
        let candidate = rootURL.appending(path: relativePath).resolvingSymlinksInPath().standardized
        let rootPath = rootURL.path(percentEncoded: false)
        let candidatePath = candidate.path(percentEncoded: false)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard candidatePath.hasPrefix(prefix), FileManager.default.fileExists(atPath: candidatePath) else { return nil }
        return candidatePath
    }
}
