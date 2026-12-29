import Foundation
import NexoProtocol

/// Coordinates the comparison modal for one project, cancelling in-flight reads when closed, and the integration of what it
/// shows, at the captured commits (`sourceCommit`, `targetCommit`). Nothing cancels an integration from here.
@MainActor
final class WorktreeCompareController {
    weak var canvas: CanvasController?
    private(set) var view: WorktreeCompareView?
    /// Last response received for the currently open comparison, including the SHAs to integrate.
    private(set) var lastReport: WorktreeCompareReport?
    private(set) var currentRequest: WorktreeCompareRequest?
    private var reading: Task<Void, Never>?
    /// Waits for the project to be on the screen, with nothing over it.
    private var untold: Untold?

    /// What the person has to hear of an integration, even if its comparison is gone. After any other refusal everything is
    /// as it was.
    private enum Untold {
        case merged(WorktreeCompareRequest)
        /// Something may have changed on the disk.
        case unfinished(DialogContent)
    }

    /// The disk may take forever to tell where a file is, and more clicks would only hold more threads.
    private var isRevealing = false

    private let canvasView: CanvasView
    private let connection: ServiceConnection
    private let notices: NoticeBoard
    private let questions: QuestionBoard
    private let environment: () -> WindowEnvironment

    init(
        canvasView: CanvasView, connection: ServiceConnection, notices: NoticeBoard, questions: QuestionBoard,
        environment: @escaping () -> WindowEnvironment
    ) {
        self.canvasView = canvasView
        self.connection = connection
        self.notices = notices
        self.questions = questions
        self.environment = environment
    }

    /// Opens the comparison modal for `worktree` against `targetBranch`.
    func open(for worktree: Worktree, targetBranch: String) {
        guard let canvas, WorktreePresentation.canCompare(worktree, targetBranch: targetBranch),
              let sourceBranch = worktree.branch else { return }
        open(WorktreeCompareRequest(
            project: canvas.workspace.folder, sourcePath: worktree.path,
            sourceBranch: sourceBranch, targetBranch: targetBranch
        ))
    }

    /// The same comparison as before. The worktree may be gone by now, and then the comparison says so.
    func open(_ request: WorktreeCompareRequest) {
        guard canvas?.workspace.folder == request.project else { return }
        currentRequest = request
        lastReport = nil

        let initial = WorktreeCompareState(
            sourceBranch: WorktreePresentation.cleanBranch(request.sourceBranch),
            targetBranch: WorktreePresentation.cleanBranch(request.targetBranch),
            content: .loading
        )
        let modal = WorktreeCompareView(state: initial, theme: canvasView.theme) { [weak self] in
            self?.act($0)
        }
        modal.onAnnounce = { [weak self] in self?.environment().announce($0) }
        show(modal)
        guard view === modal else { return }
        environment().announce("Comparando com \(initial.targetBranch)…")
        fetch(request, for: modal)
    }

    private func show(_ modal: WorktreeCompareView) {
        view = modal
        questions.show(modal) { [weak self, weak modal] in
            guard let self, view === modal else { return }
            view = nil
            stop()
        }
    }

    private func stop() {
        // The shared connection cancels only the wait. Git stops on replacement, disconnect or its own deadline.
        reading?.cancel()
        reading = nil
    }

    private func act(_ action: WorktreeCompareView.Action) {
        guard let view else { return }
        switch action {
        case .close:
            // What is being written goes to its end, and the person hears how it went.
            if !view.state.isIntegrating { questions.answer(nil) }
        case .retry: compareAgain(in: view)
        case .integrate: integrate(in: view)
        case .selectFile(let index):
            guard case .diff(let diff, _) = view.state.content, diff.files.indices.contains(index) else { return }
            var updated = view.state
            updated.content = .diff(diff, selectedIndex: index)
            view.show(updated)
        case .revealFile(let index):
            revealFile(at: index)
        }
    }

    private func compareAgain(in modal: WorktreeCompareView) {
        guard let request = currentRequest else { return }
        lastReport = nil
        let loading = WorktreeCompareState(
            sourceBranch: modal.state.sourceBranch, targetBranch: modal.state.targetBranch, content: .loading
        )
        modal.show(loading)
        environment().announce("Comparando com \(loading.targetBranch)…")
        fetch(request, for: modal)
    }

    private func fetch(_ request: WorktreeCompareRequest, for modal: WorktreeCompareView) {
        stop()
        reading = Task { [weak self, weak modal] in
            guard let self else { return }
            guard let client = await connection.connect() else {
                guard !Task.isCancelled, let modal, self.view === modal else { return }
                self.present(.problem(.failed), in: modal)
                return
            }
            guard !Task.isCancelled else { return }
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
        next.unavailableRevealIndices = []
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

    // MARK: Integrating

    private func integrate(in modal: WorktreeCompareView) {
        guard modal.state.canIntegrate, let request = currentRequest, let header = modal.state.diff?.header else { return }
        let plan = WorktreeIntegrationPlan(
            project: request.project, sourcePath: request.sourcePath,
            sourceBranch: request.sourceBranch, targetBranch: request.targetBranch,
            expectedSourceCommit: header.sourceCommit, expectedTargetCommit: header.targetCommit
        )
        var state = modal.state
        state.isIntegrating = true
        modal.show(state)
        environment().announce("Integrando em \(state.targetBranch)…")
        Task { [weak modal] in
            let client = await connection.connect()
            // Something else took the comparison away, and nothing was asked yet.
            guard modal != nil, view === modal else { return }
            var outcome = IntegrationOutcome.problem(.failed)
            if let client {
                // Without an answer nobody knows how far it went.
                do { outcome = try await client.integrate(plan) } catch { outcome = .problem(.unconfirmed) }
            }
            finish(outcome, of: request, in: modal)
        }
    }

    /// `modal` is only still there when nothing took the comparison away meanwhile.
    private func finish(_ outcome: IntegrationOutcome, of request: WorktreeCompareRequest, in modal: WorktreeCompareView?) {
        // Also after a refusal: something changed since the last list.
        canvas?.worktrees.readAnew()
        let shown = view === modal ? modal : nil
        switch outcome {
        case .merged:
            untold = .merged(request)
            if shown != nil { questions.answer(nil) }
        case .headChanged(let branch, _), .sourceChanged(let branch, _):
            if let shown { ask(.branchChanged(branch), over: shown) }
        case .problem(let problem):
            let content = DialogContent.integrationProblem(problem, target: request.targetBranch)
            if let shown {
                ask(content, over: shown)
            } else if problem == .targetUnfinished || problem == .unconfirmed {
                untold = .unfinished(content)
            }
        }
        tellOutcome()
    }

    /// Takes the place of the comparison, which comes back as it was.
    private func ask(_ content: DialogContent, over modal: WorktreeCompareView) {
        var state = modal.state
        state.isIntegrating = false
        modal.show(state)
        questions.show(content) { [weak self] answer in
            guard let self, let answer else { return }
            // The theme may have changed while it was away.
            modal.apply(canvasView.theme)
            show(modal)
            guard view === modal else { return }
            if answer == 1 { compareAgain(in: modal) } else { modal.returnToIntegrate() }
        }
    }

    /// Whoever takes away what is over the canvas, or brings the project to it, calls this.
    func tellOutcome() {
        guard let untold, !questions.isLeaving, canvas?.isOnScreen == true, canvasView.modal == nil, canvasView.openingView == nil,
              canvasView.loading == nil else { return }
        self.untold = nil
        switch untold {
        case .merged(let request): notices.notifyForAMoment(.merged(request))
        case .unfinished(let content): questions.show(content) { _ in }
        }
    }

    // MARK: Files

    /// Safely reveals the file in Finder, never opening or executing it.
    /// If the file disappeared after the diff was read, reveals the closest existing folder inside the worktree;
    /// if even the worktree folder is gone, disables the action and announces the reason to VoiceOver.
    private func revealFile(at index: Int) {
        guard !isRevealing, let view, let request = currentRequest,
              case .diff(let diff, _) = view.state.content,
              diff.files.indices.contains(index),
              view.state.canRevealFile(at: index) else { return }
        let path = diff.files[index].path, root = request.sourcePath
        isRevealing = true
        Task { [weak self, weak modal = view] in
            let target: String? = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: Self.safeRevealPath(relativePath: path, in: root))
                }
            }
            guard let self else { return }
            isRevealing = false
            guard let modal, self.view === modal else { return }
            if let target {
                environment().revealFolder(target)
                return
            }
            var updated = modal.state
            updated.unavailableRevealIndices.insert(index)
            modal.show(updated)
            environment().announce("O arquivo não está mais disponível nesta worktree.")
        }
    }

    /// Resolves `relativePath` inside `root` without allowing path traversal or symlinks escaping the worktree.
    /// If the file no longer exists on disk, falls back to the closest existing ancestor directory inside `root`.
    nonisolated static func safeRevealPath(relativePath: String, in root: String) -> String? {
        guard WorktreeCompareState.isSafeRelativePath(relativePath) else { return nil }
        var rootInfo = stat()
        guard stat(root, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR else { return nil }
        let rootURL = URL(filePath: root).resolvingSymlinksInPath().standardized
        let rootPath = rootURL.path(percentEncoded: false)
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        let components = relativePath.split(separator: "/").map(String.init)
        let exactURL = components.reduce(rootURL) { $0.appending(path: $1) }
        var targetInfo = stat()
        if lstat(exactURL.path(percentEncoded: false), &targetInfo) == 0 {
            let resolved = exactURL.resolvingSymlinksInPath().standardized.path(percentEncoded: false)
            guard resolved.hasPrefix(prefix), FileManager.default.fileExists(atPath: resolved) else { return nil }
            return resolved
        }

        // File disappeared after comparison: walk up to the closest existing folder inside the worktree.
        for count in stride(from: components.count - 1, through: 0, by: -1) {
            let candidateURL = count == 0 ? rootURL : components.prefix(count).reduce(rootURL) { $0.appending(path: $1) }
            let rawCandidate = candidateURL.path(percentEncoded: false)
            var info = stat()
            guard lstat(rawCandidate, &info) == 0 else { continue }
            let resolved = candidateURL.resolvingSymlinksInPath().standardized.path(percentEncoded: false)
            guard resolved == rootPath || resolved.hasPrefix(prefix) else { return nil }
            var resolvedInfo = stat()
            if stat(resolved, &resolvedInfo) == 0, resolvedInfo.st_mode & S_IFMT == S_IFDIR {
                return resolved
            }
        }
        return nil
    }
}
