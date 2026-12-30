import Foundation
import NexoProtocol

/// Takes the worktrees of one project away. The service looks at each one, the person says yes to what it found, and then the
/// service does the work, which goes on if the window leaves. `CanvasController` has the area.
@MainActor
final class WorktreeRemover {
    weak var canvas: CanvasController?
    /// The one the service is looking at, for the panel. Once it is another, or none, the answer does not count.
    private(set) var checked: Worktree?
    private(set) var inspection: Task<Void, Never>?
    /// The person said yes, and there is still nothing to tell them of how it ended. No other one starts meanwhile.
    private(set) var isRemoving = false
    /// The one that is leaving now. Until it is known how that ended, nothing else is done with it.
    private(set) var leaving: Worktree?
    /// Of the removal on its way. Only its own project shows it, and another one may have a branch with this name.
    private var progress: CanvasNotice?
    /// The service did not say how this one ended, and will not if it leaves before that. `stranded` is of the ones that had
    /// stopped halfway before it.
    private var unanswered: (worktree: Worktree, stranded: Set<UUID>)?
    /// What the person still has to hear, in the order it came. See `CanvasController.tellFailure`.
    private var untold: [Outcome] = []

    /// A question about what to remove waits for the end of another removal, and the rest goes before it.
    var turn: Int? {
        guard let first = untold.first else { return nil }
        return if isRemoving, case .clean = first.news { nil } else { first.turn }
    }

    private struct Outcome {
        let turn: Int
        let news: News
        let worktree: Worktree
        /// It could not be told at once.
        var isOld = false
    }

    private enum News {
        case clean(RemovalPreview)
        case removed(branch: String)
        case problem(RemovalFailure)

        init(_ report: RemovalReport, of worktree: Worktree) {
            self = switch report {
            case .clean(let preview): .clean(preview)
            case .blocked(let problem, let branch): .problem(.blocked(problem, name: branch ?? worktree.title))
            }
        }
    }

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

    var state: WorktreePanelModel.Removal {
        isRemoving ? .underway : checked.map { .checking($0) } ?? .none
    }

    // MARK: Looking

    /// From the panel, which stays until there is an answer.
    func inspect(_ worktree: Worktree) {
        guard checked == nil, canvas?.canRemove(worktree) == true else { return }
        checked = worktree
        canvas?.onWorktreesChange?()
        environment().announce("Conferindo \(WorktreePresentation.title(of: worktree))…")
        inspection = Task {
            let news = await look(at: worktree)
            guard !Task.isCancelled else { return }
            checked = nil
            inspection = nil
            // Without the service the canvas says why, and the panel would be over it.
            canvasView.show(worktreePanel: nil)
            guard let news else { return }
            // What was found before, and still waits, is about the same folder.
            untold.removeAll { if case .clean = $0.news { $0.worktree.path == worktree.path } else { false } }
            finish(news, about: worktree, isExpected: true)
        }
    }

    /// The panel left, or the person went to another row.
    func cancel() {
        guard checked != nil else { return }
        inspection?.cancel()
        inspection = nil
        checked = nil
        canvas?.onWorktreesChange?()
    }

    /// `nil` when there was nobody to answer.
    private func look(at worktree: Worktree) async -> News? {
        guard let canvas, let client = await connection.connect(), !Task.isCancelled else { return nil }
        let request = Request.inspectRemoval(
            folder: worktree.path, worktree: WorktreeClaim(project: canvas.workspace.folder, identity: worktree.identity),
            projects: canvas.projectFolders()
        )
        do {
            return News(try await client.request(request, as: RemovalReport.self, isCancellable: true), of: worktree)
        } catch NexoError.channelClosed {
            return nil
        } catch {
            return .problem(.blocked(.git(.other), name: worktree.title))
        }
    }

    // MARK: Removing

    private func remove(_ worktree: Worktree, _ preview: RemovalPreview) {
        // Without the service, its notice is already on the canvas.
        guard !isRemoving, let client = connection.client else { return }
        isRemoving = true
        leaving = worktree
        progress = .removing(preview.branch)
        showProgress()
        canvas?.onWorktreesChange?()
        unanswered = (worktree, Set(connection.stranded.map(\.id)))
        Task {
            var news: News?
            do {
                let outcome = try await client.request(.removeWorktree(ticket: preview.ticket), as: RemovalOutcome.self)
                unanswered = nil
                endProgress()
                // The person took too long to answer, or something else asked meanwhile.
                news = outcome == .expired ? await look(at: worktree) : take(outcome, of: worktree)
            } catch NexoError.channelClosed {
                // It may have been removed or not. The next service puts back what is halfway, and `serviceIsBack` tells the rest.
            } catch {
                unanswered = nil
                news = .problem(.unknown)
            }
            endProgress()
            finish(news, about: worktree)
            // Whatever the answer, only the list says what there is now.
            canvas?.worktrees.readAnew()
        }
    }

    /// The next service told of all that is halfway. Without the removal that nobody answered for, there is nothing else to
    /// wait for, and the person hears so.
    func serviceIsBack() {
        guard let (worktree, before) = unanswered else { return }
        unanswered = nil
        let folder = CleanName.withoutControls(worktree.path)
        guard !connection.stranded.contains(where: { $0.folder == folder && !before.contains($0.id) }) else { return }
        tell(.problem(.unknown), about: worktree)
    }

    /// Also when the project comes back to the screen.
    func showProgress() {
        if let progress, canvas?.isOnScreen == true, !notices.has(progress) { notices.notify(progress) }
    }

    private func endProgress() {
        if let progress, canvas?.isOnScreen == true { notices.dismiss(progress) }
        progress = nil
    }

    /// Answers what the person has to hear.
    private func take(_ outcome: RemovalOutcome, of worktree: Worktree) -> News? {
        switch outcome {
        case .removed(let branch):
            canvas?.worktreeRemoved(worktree)
            return .removed(branch: branch)
        case .trashed: return .problem(.inTrash)
        case .changed(let report): return News(report, of: worktree)
        case .refused: return .problem(.refused)
        case .stranded(let folder): connection.tell(folder)
        case .expired: break
        }
        return nil
    }

    /// `turn` is of what the service looked at again, which does not lose its place.
    private func finish(_ news: News?, about worktree: Worktree, turn: Int? = nil, isExpected: Bool = false) {
        isRemoving = false
        leaving = nil
        canvas?.onWorktreesChange?()
        guard let news else {
            canvas?.tellFailure()
            return
        }
        tell(news, about: worktree, turn: turn, isExpected: isExpected)
    }

    private func tell(_ news: News, about worktree: Worktree, turn: Int? = nil, isExpected: Bool = false) {
        guard let canvas else { return }
        let turn = turn ?? canvas.newTurn()
        wait(Outcome(turn: turn, news: news, worktree: worktree))
        canvas.tellFailure(expecting: isExpected ? turn : nil)
        if let index = untold.firstIndex(where: { $0.turn == turn }) { untold[index].isOld = true }
    }

    private func wait(_ outcome: Outcome) {
        untold.insert(outcome, at: untold.firstIndex { $0.turn > outcome.turn } ?? untold.endIndex)
    }

    // MARK: Telling

    /// The first one. The canvas knows when.
    func tellOutcome() {
        guard turn != nil else { return }
        let outcome = untold.removeFirst(), worktree = outcome.worktree
        switch outcome.news {
        case .clean where outcome.isOld: lookAgain(at: worktree, turn: outcome.turn)
        case .clean(let preview):
            ask(about: worktree, preview) { [weak self] answer in
                guard let self else { return }
                if answer == 1 { remove(worktree, preview) } else { keep(outcome, ifLeaving: answer) }
            }
        case .removed(let branch): notices.notifyForAMoment(.areaRemoved(branch: branch))
        case .problem(let failure):
            questions.show(.notRemoved(failure)) { [weak self] answer in
                guard let self else { return }
                if answer == 1 { act(failure.remedy, worktree) } else { keep(outcome, ifLeaving: answer) }
            }
        }
    }

    /// What the service found may not be so anymore by the time the person comes back to it.
    private func lookAgain(at worktree: Worktree, turn: Int) {
        isRemoving = true
        canvas?.onWorktreesChange?()
        Task { finish(await look(at: worktree), about: worktree, turn: turn) }
    }

    /// Leaving took the question away, and the person may still stay.
    private func keep(_ outcome: Outcome, ifLeaving answer: Int?) {
        guard answer == nil, questions.isLeaving else { return }
        var outcome = outcome
        outcome.isOld = true
        wait(outcome)
    }

    private func ask(about worktree: Worktree, _ preview: RemovalPreview, onAnswer: @escaping (Int?) -> Void) {
        let folder = TerminalFrameView.abbreviate(worktree.path, home: environment().home)
        weak var asked: RemovalQuestionView?
        let view = RemovalQuestionView(
            branch: CleanName.withoutControls(preview.branch), folder: CleanName.withSigns(folder), files: preview.ignored,
            theme: canvasView.theme
        ) { [weak self] in
            self?.questions.answer($0, from: asked)
        }
        asked = view
        questions.ask(view, onAnswer: onAnswer)
    }

    private func act(_ remedy: RemovalRemedy?, _ worktree: Worktree) {
        switch remedy {
        case .review, .check: environment().revealFolder(worktree.path)
        case .area: canvas?.choose(worktree)
        case .worktrees: canvas?.onShowWorktrees?()
        case nil: break
        }
    }
}
