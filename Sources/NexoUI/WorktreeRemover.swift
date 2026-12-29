import NexoProtocol

/// Takes the worktrees of one project away. The service looks at each one, the person says yes to what it found, and then the
/// service does the work, which goes on if the window leaves. `CanvasController` has the area.
@MainActor
final class WorktreeRemover {
    weak var canvas: CanvasController?
    /// The one the service is looking at, for the panel. Once it is another, or none, the answer does not count.
    private(set) var checked: Worktree?
    private(set) var inspection: Task<Void, Never>?
    /// The person said yes, and the service has not said how it ended.
    private(set) var isRemoving = false
    /// Waits for the project to be on the screen, with nothing over it.
    private var pending: (news: News, worktree: Worktree)?

    /// What the person has to hear.
    private enum News {
        case clean(RemovalPreview)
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
        isRemoving ? .underway : checked.map { .checking($0.path) } ?? .none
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
            if let news { tell(news, about: worktree) }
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
        let notice = CanvasNotice.removing(preview.branch)
        notices.notify(notice)
        canvas?.onWorktreesChange?()
        Task {
            let outcome: RemovalOutcome?
            do {
                outcome = try await client.request(.removeWorktree(ticket: preview.ticket), as: RemovalOutcome.self)
            } catch NexoError.channelClosed {
                // It may have been removed or not, and the next service puts back what is halfway.
                outcome = nil
            } catch {
                outcome = .refused
            }
            isRemoving = false
            notices.dismiss(notice)
            canvas?.onWorktreesChange?()
            await take(outcome, of: worktree)
            // Whatever the answer, only the list says what there is now.
            canvas?.worktrees.readAnew()
        }
    }

    private func take(_ outcome: RemovalOutcome?, of worktree: Worktree) async {
        switch outcome {
        case .removed(let branch)?:
            canvas?.worktreeRemoved(worktree)
            if canvas?.isOnScreen == true { notices.notifyForAMoment(.areaRemoved(branch: branch)) }
        case .trashed?: tell(.problem(.inTrash), about: worktree)
        case .changed(let report)?: tell(News(report, of: worktree), about: worktree)
        case .expired?:
            // The person took too long to answer, or something else asked meanwhile.
            if let news = await look(at: worktree) { tell(news, about: worktree) }
        case .refused?: tell(.problem(.refused), about: worktree)
        case .stranded(let folder)?: connection.tell(folder)
        case nil: break
        }
    }

    // MARK: Telling

    private func tell(_ news: News, about worktree: Worktree) {
        pending = (news, worktree)
        tellOutcome()
    }

    /// Whoever takes away what is over the canvas, or brings the project to it, calls this.
    func tellOutcome() {
        guard let (news, worktree) = pending, canvas?.canTellFailure == true else { return }
        pending = nil
        switch news {
        case .clean(let preview):
            ask(about: preview) { [weak self] answer in
                guard let self else { return }
                if answer == 1 { remove(worktree, preview) } else { keep(news, worktree, ifLeaving: answer) }
            }
        case .problem(let failure):
            questions.show(.notRemoved(failure)) { [weak self] answer in
                guard let self else { return }
                if answer == 1 { act(failure.remedy, worktree) } else { keep(news, worktree, ifLeaving: answer) }
            }
        }
    }

    /// Leaving took the question away, and the person may still stay.
    private func keep(_ news: News, _ worktree: Worktree, ifLeaving answer: Int?) {
        if answer == nil, questions.isLeaving { pending = (news, worktree) }
    }

    private func ask(about preview: RemovalPreview, onAnswer: @escaping (Int?) -> Void) {
        let content = DialogContent.removal(ofBranch: preview.branch)
        if preview.ignored.isEmpty { return questions.show(content, onAnswer: onAnswer) }
        let view = RemovalListView(content, files: preview.ignored, theme: canvasView.theme) { [weak self] in
            self?.questions.answer($0)
        }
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
