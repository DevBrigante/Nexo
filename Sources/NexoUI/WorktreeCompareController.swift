import Foundation
import NexoProtocol

/// Coordinates the comparison modal for one project, cancelling in-flight reads when closed, and the integration of what it
/// shows, at the captured commits (`sourceCommit`, `targetCommit`), up to the resolution of its conflicts. Nothing cancels an
/// integration from here.
@MainActor
final class WorktreeCompareController {
    weak var canvas: CanvasController?
    private(set) var view: WorktreeCompareView?
    /// Last response received for the currently open comparison, including the SHAs to integrate.
    private(set) var lastReport: WorktreeCompareReport?
    private(set) var currentRequest: WorktreeCompareRequest?
    /// The conflicts that the person is resolving. They take the place of the comparison, and end with this.
    private(set) var resolver: ConflictResolver?
    private var reading: Task<Void, Never>?
    /// The integration the service has of this project. Until it answers or the connection closes, there is no other.
    private var unanswered: Unanswered?
    /// The folder of the worktree that it integrates.
    private(set) var unansweredSource: String?
    /// What the person still has to hear, in the order it came. See `CanvasController.tellFailure`.
    private var untold: [Outcome] = []
    var turn: Int? { untold.first?.turn }

    private enum Unanswered {
        case waiting
        /// The person was told that nobody knows how it went.
        case givenUp
    }

    private struct Outcome {
        enum News {
            case merged
            /// With where to go back to, unless something took it away before the answer.
            case refused(DialogContent, from: Screen?)
            case conflicts(ConflictResolver)
        }

        let turn: Int
        let request: WorktreeCompareRequest
        let news: News
    }

    /// Where an integration was asked for.
    private enum Screen {
        case comparison(WorktreeCompareView)
        case resolution(ConflictResolver)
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

    /// The same comparison as before. The worktree may be gone by now, and then the comparison says so. One that is leaving has
    /// nothing to compare.
    func open(_ request: WorktreeCompareRequest) {
        guard let canvas, canvas.workspace.folder == request.project, canvas.remover.leaving?.path != request.sourcePath
        else { return }
        currentRequest = request
        lastReport = nil

        let initial = WorktreeCompareState(
            sourceBranch: WorktreePresentation.cleanBranch(request.sourceBranch),
            targetBranch: WorktreePresentation.cleanBranch(request.targetBranch),
            content: .loading, isUnanswered: isUnanswered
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
            sourceBranch: modal.state.sourceBranch, targetBranch: modal.state.targetBranch, content: .loading,
            isUnanswered: isUnanswered
        )
        modal.show(loading)
        environment().announce("Comparando com \(loading.targetBranch)…")
        fetch(request, for: modal)
    }

    private func fetch(_ request: WorktreeCompareRequest, for modal: WorktreeCompareView) {
        stop()
        let folders = [request.project] + [canvas?.mainFolder].compactMap(\.self).filter { $0 != request.project }
        reading = Task { [weak self, weak modal] in
            guard let self else { return }
            guard let client = await connection.connect() else {
                guard !Task.isCancelled, let modal, self.view === modal else { return }
                self.present(.problem(.failed), in: modal)
                return
            }
            guard !Task.isCancelled else { return }
            var report: WorktreeCompareReport
            do {
                report = try await client.request(
                    .compareWorktree(request), as: WorktreeCompareReport.self, isCancellable: true
                )
                if report == .problem(.notRepository) {
                    report = .problem(try await self.whyNoRepository(in: folders, client))
                }
            } catch is CancellationError {
                return
            } catch {
                report = .problem(.failed)
            }
            guard !Task.isCancelled, let modal, self.view === modal else { return }
            self.present(report, in: modal)
        }
    }

    /// Without its folder there is no repository to find either, as when its disk is not connected. The one of a project in a
    /// linked worktree is with the main one, which may be in another disk.
    private func whyNoRepository(in folders: [String], _ client: NexoClient) async throws -> WorktreeCompareProblem {
        for folder in folders {
            switch try await client.request(.inspectFolder(folder, .presence), as: FolderReport.self, isCancellable: true) {
            case .ready: continue
            case .missing, .volumeMissing, .notResponding: return .sourceMissing
            case .denied: return .noAccess
            }
        }
        return .notRepository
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

    var isUnanswered: Bool { unanswered != nil }

    private func integrate(in modal: WorktreeCompareView) {
        guard modal.state.canIntegrate, !isUnanswered, let request = currentRequest, let diff = modal.state.diff else { return }
        let plan = WorktreeIntegrationPlan(
            project: request.project, sourcePath: request.sourcePath,
            sourceBranch: request.sourceBranch, targetBranch: request.targetBranch,
            expectedSourceCommit: diff.header.sourceCommit, expectedTargetCommit: diff.header.targetCommit
        )
        var state = modal.state
        state.isIntegrating = true
        state.isUnanswered = true
        modal.show(state)
        send(ComparedIntegration(request: request, plan: plan, diff: diff), from: .comparison(modal)) {
            try await $0.integrate(plan)
        }
    }

    private func finish(_ resolved: ResolvedIntegration, of resolver: ConflictResolver) {
        guard !isUnanswered else { return resolver.appear() }
        resolver.show(isIntegrating: true, isUnanswered: true)
        resolver.appear()
        send(resolver.integration, from: .resolution(resolver)) { try await $0.finishIntegration(resolved) }
    }

    /// The screen already says that it waits.
    private func send(
        _ integration: ComparedIntegration, from screen: Screen,
        _ ask: @escaping @Sendable (NexoClient) async throws -> IntegrationOutcome
    ) {
        unanswered = .waiting
        unansweredSource = integration.request.sourcePath
        environment().announce("Integrando em \(WorktreePresentation.cleanBranch(integration.request.targetBranch))…")
        Task {
            defer { questions.onAvailable?() }
            let client = await connection.connect()
            // Something else took the screen away, and nothing was asked yet.
            guard isOpen(screen) else { return answered() }
            guard let client else {
                answered()
                return finish(.problem(.failed), of: integration, in: screen)
            }
            let patience = giveUpLater(on: integration, in: screen)
            let outcome: IntegrationOutcome
            // Without an answer nobody knows how far it went.
            do { outcome = try await ask(client) } catch { outcome = .problem(.unconfirmed) }
            patience.cancel()
            let isLate = unanswered == .givenUp
            answered()
            if isLate { canvas?.worktrees.readAnew() } else { finish(outcome, of: integration, in: screen) }
        }
    }

    /// The service goes on with it: only the wait of the person ends. It stops while the Mac sleeps, as the service does.
    private func giveUpLater(on integration: ComparedIntegration, in screen: Screen) -> Task<Void, Never> {
        Task { [weak self, limit = environment().integrationLimit] in
            try? await Task.sleep(for: limit, clock: .suspending)
            guard !Task.isCancelled, let self else { return }
            unanswered = .givenUp
            finish(.problem(.unconfirmed), of: integration, in: screen)
        }
    }

    /// Nothing took it away. The question about leaving only hides a resolution.
    private func isOpen(_ screen: Screen) -> Bool {
        switch screen {
        case .comparison(let modal): view === modal
        case .resolution(let resolver): self.resolver === resolver
        }
    }

    private func isShown(_ screen: Screen) -> Bool {
        switch screen {
        case .comparison(let modal): view === modal
        case .resolution(let resolver): self.resolver === resolver && resolver.isShown
        }
    }

    /// Another one may be asked for, also in a comparison that was opened meanwhile.
    private func answered() {
        unanswered = nil
        unansweredSource = nil
        canvas?.onWorktreesChange?()
        if let resolver, !resolver.view.state.isIntegrating { resolver.show(isIntegrating: false, isUnanswered: false) }
        guard let view, !view.state.isIntegrating, view.state.isUnanswered else { return }
        var state = view.state
        state.isUnanswered = false
        view.show(state)
    }

    private func finish(_ outcome: IntegrationOutcome, of integration: ComparedIntegration, in screen: Screen) {
        guard let canvas else { return }
        // Also after a refusal: something changed since the last list.
        canvas.worktrees.readAnew()
        let request = integration.request, wasShown = isShown(screen), origin = isOpen(screen) ? screen : nil
        func refused(_ content: DialogContent) -> Outcome.News { .refused(content, from: origin) }
        let news: Outcome.News
        switch (outcome, screen) {
        case (.merged, _): news = .merged
        case (.headChanged(let branch, _), _), (.sourceChanged(let branch, _), _): news = refused(.branchChanged(branch))
        case (.problem(let problem), _): news = refused(.integrationProblem(problem, target: request.targetBranch))
        case (.conflicts(let files), .comparison):
            let found = ConflictResolver(
                integration, files: files, canvasView: canvasView, connection: connection, questions: questions,
                environment: environment
            )
            // It takes the place of the comparison, and whatever came before goes on waiting for the canvas.
            if wasShown { return resolve(found) }
            news = .conflicts(found)
        // There was a choice for each of them.
        case (.conflicts, .resolution): news = refused(.integrationProblem(.failed, target: request.targetBranch))
        }
        // The person is looking at it, and with nothing before it a refusal takes its place at once.
        let isExpected = if case .refused = news { wasShown } else { false }, turn = canvas.newTurn()
        untold.append(Outcome(turn: turn, request: request, news: news))
        // What came before is told first, and the screen comes back after its own.
        switch origin {
        case .comparison?: questions.answer(nil)
        case .resolution(let resolver)?:
            resolver.stepAside()
            if case .merged = news { self.resolver = nil }
        case nil: break
        }
        canvas.tellFailure(expecting: isExpected ? turn : nil)
    }

    private func resolve(_ found: ConflictResolver) {
        resolver = found
        found.onGone = { [weak self, weak found] in
            guard let self, resolver === found else { return }
            resolver = nil
        }
        found.onFinish = { [weak self, weak found] resolved in
            guard let self, let found, resolver === found else { return }
            finish(resolved, of: found)
        }
        found.onProblem = { [weak self, weak found] outcome in
            guard let self, let found, resolver === found else { return }
            finish(outcome, of: found.integration, in: .resolution(found))
        }
        // When it had to wait, another integration may be on its way.
        found.show(isIntegrating: false, isUnanswered: isUnanswered)
        found.appear()
        found.announce()
    }

    /// The conflicts that the question about leaving hid. The ones with something to be told come back after it.
    func returnToConflicts() -> Bool {
        guard let resolver, !untold.contains(where: { isAbout(resolver, $0) }) else { return false }
        resolver.appear()
        return true
    }

    /// The first one. The canvas knows when.
    func tellOutcome() {
        guard let outcome = untold.first else { return }
        switch outcome.news {
        case .merged:
            untold.removeFirst()
            notices.notifyForAMoment(.merged(outcome.request))
        case .conflicts(let found):
            untold.removeFirst()
            resolve(found)
        case .refused(let content, let screen): tell(content, of: outcome.request, from: screen)
        }
    }

    private func isAbout(_ resolver: ConflictResolver, _ outcome: Outcome) -> Bool {
        if case .refused(_, .resolution(let other)?) = outcome.news { other === resolver } else { false }
    }

    private func tell(_ refusal: DialogContent, of request: WorktreeCompareRequest, from screen: Screen?) {
        questions.show(refusal) { [weak self] answer in
            guard let self else { return }
            // Something took it away, such as leaving. The person may still stay, and then it comes back. What was chosen for
            // the conflicts only waits for that.
            guard let answer else {
                if !questions.isLeaving { forget(screen) }
                return
            }
            untold.removeFirst()
            switch screen {
            case .comparison(let modal)?: goBack(to: modal, of: request, comparingAgain: answer == 1)
            case .resolution(let origin)? where answer == 0 && resolver === origin:
                origin.show(isIntegrating: false, isUnanswered: isUnanswered)
                origin.appear()
            case .resolution?, nil:
                // The commits are others, and so are the conflicts.
                forget(screen)
                if answer == 1 { open(request) }
            }
        }
    }

    /// What was chosen for the conflicts is gone, also when it was not on the screen and only waited to come back.
    func leaveProject() { resolver = nil }

    private func forget(_ screen: Screen?) {
        if case .resolution(let origin)? = screen, resolver === origin { resolver = nil }
    }

    /// The comparison as it was.
    private func goBack(to modal: WorktreeCompareView, of request: WorktreeCompareRequest, comparingAgain: Bool) {
        currentRequest = request
        var state = modal.state
        state.isIntegrating = false
        state.isUnanswered = isUnanswered
        modal.show(state)
        // The theme may have changed while it was away.
        modal.apply(canvasView.theme)
        show(modal)
        guard view === modal else { return }
        if comparingAgain { compareAgain(in: modal) } else { modal.returnToIntegrate() }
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
