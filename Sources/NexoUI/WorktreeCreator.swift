import NexoProtocol

/// Makes the worktrees of one project: the form, the list of the branches, and what went wrong. The service does the work, and
/// `CanvasController` has the area. What the person filled in stays here while the form is closed.
@MainActor
final class WorktreeCreator {
    weak var canvas: CanvasController?
    private(set) var draft: WorktreeDraft?
    /// Never both.
    private(set) var form: WorktreeFormView?
    private(set) var list: BranchListView?
    /// The list came by itself, and giving it up does not go to the form.
    private var isListAlone = false
    /// What the person had filled in when the list came by itself, which has nothing to do with it.
    private var draftOfForm: WorktreeDraft?
    private var branches: BranchReport?
    /// What the service said last of what is filled in.
    private var problem: WorktreeProblem?
    /// From the first time the person asked for the worktree or took away the name. Before that, an empty name is not a mistake.
    private var needsName = false
    /// The person asked for it, and the service is looking at it once more.
    private var isStarting = false
    /// The question about what is filled in. Another one cancels it, and what it hears after that does not count.
    private(set) var lookup: Task<Void, Never>?
    /// The same, for the branches.
    private(set) var readingOfBranches: Task<Void, Never>?
    private(set) var isPicking = false
    /// The service has one of this window to make. Another waits for the person to ask again.
    private(set) var isMaking = false
    /// Waits for the project to be on the screen, with nothing over it.
    private var failure: Failure?

    private struct Failure {
        let problem: WorktreeProblem
        let plan: WorktreePlan
        let draft: WorktreeDraft
    }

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

    // MARK: Opening

    /// With what was there before, if the person left it halfway.
    func open() {
        guard let canvas, canvas.canCreateWorktree, let base = canvas.baseOfNewWorktree else { return }
        prepareDraft(for: canvas.workspace.folder, base)
        showForm()
    }

    /// The branches, with this one selected: a worktree that left keeps it. Nothing is made unless the person asks.
    func openList(selecting branch: String) {
        guard let canvas, canvas.canCreateWorktree, let base = canvas.baseOfNewWorktree else { return }
        let project = canvas.workspace.folder, before = draft?.project == project ? draft : nil
        draft = WorktreeDraft(project: project, home: environment().home, base: base)
        draft?.existing = branch
        // The ones of before may still say that it is in the worktree that left.
        branches = nil
        draftOfForm = before
        isListAlone = true
        showList()
    }

    /// The list that came by itself is done, and the form goes back to what it had.
    private func leaveLoneList() {
        guard isListAlone else { return }
        isListAlone = false
        draft = draftOfForm
        draftOfForm = nil
    }

    private func prepareDraft(for project: String, _ base: WorktreePlan.Base) {
        guard draft?.project != project else { return }
        draft = WorktreeDraft(project: project, home: environment().home, base: base)
        branches = nil
    }

    private func showForm(startingAt field: WorktreeField = .branch) {
        guard draft != nil else { return }
        let view = WorktreeFormView(theme: canvasView.theme, clipboard: environment().clipboard) { [weak self] in self?.act($0) }
        view.firstField = field
        form = view
        problem = nil
        needsName = false
        // The keyboard finds what is written.
        sync()
        questions.show(view) { [weak self, weak view] in
            guard let self, form === view else { return }
            form = nil
            stop()
        }
        guard form === view else { return }
        readBranches()
        check()
    }

    private func showList() {
        guard draft != nil else { return }
        let view = BranchListView(theme: canvasView.theme) { [weak self] in self?.act($0) }
        view.onAnnounce = { [weak self] in self?.environment().announce($0) }
        list = view
        questions.show(view) { [weak self, weak view] in
            guard let self, list === view else { return }
            list = nil
            leaveLoneList()
            stop()
        }
        guard list === view else { return }
        problem = nil
        chooseBranch()
        sync()
        readBranches()
        canvas?.worktrees.refresh()
        check()
    }

    /// Nothing that is still to be answered matters any more.
    private func stop() {
        lookup?.cancel()
        isStarting = false
        readingOfBranches?.cancel()
    }

    // MARK: What the person does

    private func act(_ action: WorktreeFormView.Action) {
        guard form != nil, !isStarting || action == .back else { return }
        switch action {
        case .back: questions.answer(nil)
        case .create: create()
        case .useExisting: showList()
        case .chooseFolder: chooseFolder()
        case .start(let base):
            draft?.base = base
            sync()
            check()
        case .rename(let name):
            draft?.rename(to: name)
            if draft?.isNameBlank == true { needsName = true } else if problem == .blankName { problem = nil }
            sync()
            check(after: environment().typingPause)
        case .writeFolder(let folder):
            draft?.writeFolder(folder)
            sync()
            check(after: environment().typingPause)
        }
    }

    private func act(_ action: BranchListView.Action) {
        guard let list, !isStarting || action == .back else { return }
        switch action {
        case .back: if isListAlone { questions.answer(nil) } else { showForm() }
        case .retry: readBranches(reconnecting: true)
        case .select(let branch):
            draft?.existing = branch
            problem = nil
            sync()
            check()
        case .confirm:
            switch list.state.rows.first(where: { $0.branch == draft?.existing })?.place {
            case .free: create()
            case .area(let worktree, _):
                questions.answer(nil)
                canvas?.choose(worktree)
            case .elsewhere, .unknown, nil:
                if isListAlone { questions.answer(nil) }
                if draft == nil { open() } else { showForm() }
            }
        }
    }

    private func chooseFolder() {
        guard !isPicking, let view = form ?? list else { return }
        isPicking = true
        Task {
            defer { isPicking = false }
            let chosen = await environment().folderPicker.pick(message: "Escolha a pasta de destino.", prompt: "Escolher")
            guard let chosen, view === form || view === list else { return }
            draft?.choose(parent: chosen)
            sync()
            check()
        }
    }

    // MARK: What the service says

    /// `nil` when there is nothing to ask about.
    private var plan: WorktreePlan? {
        guard let draft else { return nil }
        guard let list else { return draft.newPlan }
        let place = list.state.rows.first { $0.branch == draft.existing }?.place
        return place == .free ? draft.existingPlan : nil
    }

    /// Asks about what is filled in. What was wrong stays until there is an answer, or the form would jump at each key.
    private func check(after pause: Duration = .zero) {
        lookup?.cancel()
        guard let plan else {
            if form != nil { problem = needsName ? .blankName : nil }
            return sync()
        }
        lookup = Task {
            if pause > .zero { try? await Task.sleep(for: pause) }
            guard !Task.isCancelled else { return }
            // Without an answer, what was wrong may still be.
            guard let answer = await ask(about: plan), !Task.isCancelled else { return }
            settle(answer.problem, plan)
        }
    }

    private func ask(about plan: WorktreePlan) async -> WorktreeCheck? {
        try? await connection.client?.request(.checkWorktree(plan), as: WorktreeCheck.self, isCancellable: true)
    }

    private func settle(_ answer: WorktreeProblem?, _ plan: WorktreePlan) {
        if avoidFolder(of: plan, after: answer) { return check() }
        problem = FieldProblem(answer) == nil ? nil : answer
        switch answer {
        case .branchMissing: readBranches()
        case .branchInUse where list != nil:
            // The list says where it is.
            problem = nil
            readBranches()
        default: break
        }
        sync()
    }

    /// A folder nobody chose is not a mistake of the person while there is another to suggest.
    private func avoidFolder(of plan: WorktreePlan, after answer: WorktreeProblem?) -> Bool {
        guard answer == .folderOccupied || answer == .folderInvalid, draft?.avoidFolder(of: plan) == true else { return false }
        sync()
        return true
    }

    private func readBranches(reconnecting: Bool = false) {
        guard let project = draft?.project else { return }
        readingOfBranches?.cancel()
        readingOfBranches = Task {
            if reconnecting { await connection.retry() }
            guard !Task.isCancelled else { return }
            let answer = try? await connection.client?.request(
                .branches(folder: project), as: BranchReport.self, isCancellable: true
            )
            guard !Task.isCancelled else { return }
            // One that fails does not take the place of a good one.
            if case .branches? = answer { branches = answer } else if case .branches? = branches {} else { branches = .unreadable }
            let before = draft?.existing
            chooseBranch()
            sync()
            if list != nil, draft?.existing != before { check() }
        }
    }

    /// The first that is free, unless the person chose another. When that one is gone, nothing takes its place by itself.
    private func chooseBranch() {
        guard list != nil, case .branches(let all, _)? = branches else { return }
        if let existing = draft?.existing {
            if all.contains(where: { $0.name == existing }) { return }
            draft?.existing = nil
            if problem == .branchMissing { return }
        } else if problem == .branchMissing {
            return
        }
        draft?.existing = (all.first { !$0.isInUse } ?? all.first)?.name
    }

    // MARK: Making it

    private func create() {
        guard !isStarting else { return }
        needsName = true
        guard let plan, let draft else { return check() }
        lookup?.cancel()
        isStarting = true
        sync()
        lookup = Task {
            let isConnected = await connection.connect() != nil
            guard !Task.isCancelled else { return }
            let answer = isConnected ? await ask(about: plan) : nil
            guard !Task.isCancelled else { return }
            isStarting = false
            // Without the service the canvas says why, and this is over it. What was filled in stays.
            guard let answer else { return questions.answer(nil) }
            if avoidFolder(of: plan, after: answer.problem) { return create() }
            guard let problem = answer.problem else { return start(plan, draft) }
            if FieldProblem(problem) != nil, !needsQuestion(problem, plan) { return settle(problem, plan) }
            questions.answer(nil)
            fail(Failure(problem: problem, plan: plan, draft: draft))
        }
    }

    private func start(_ plan: WorktreePlan, _ draft: WorktreeDraft) {
        questions.answer(nil)
        guard !isMaking, let client = connection.client else {
            return fail(Failure(problem: isMaking ? .gitBusy : .interrupted, plan: plan, draft: draft))
        }
        isMaking = true
        if self.draft == draft { self.draft = nil }
        canvas?.startMaking(plan)
        Task {
            let outcome: WorktreeOutcome
            do {
                outcome = try await client.request(.createWorktree(plan), as: WorktreeOutcome.self)
            } catch NexoError.channelClosed {
                outcome = .failed(.interrupted, leavesWorktree: true)
            } catch {
                outcome = .failed(.other, leavesWorktree: true)
            }
            isMaking = false
            let made: Worktree? = if case .created(let worktree) = outcome { worktree } else { nil }
            canvas?.finishMaking(made)
            // Also after a failure: only the list says what it left.
            canvas?.worktrees.readAnew()
            if case .failed(let problem, _) = outcome { fail(Failure(problem: problem, plan: plan, draft: draft)) }
        }
    }

    // MARK: What went wrong

    /// The list has no field for the folder.
    private func needsQuestion(_ problem: WorktreeProblem, _ plan: WorktreePlan) -> Bool {
        problem == .folderOccupied || (!plan.isNew && FieldProblem(problem)?.field == .folder)
    }

    private func fail(_ failure: Failure) {
        // The person may be filling in another one by now.
        if draft == nil { draft = failure.draft }
        self.failure = failure
        tellFailure()
    }

    /// Whoever takes away what is over the canvas, or brings the project to it, calls this.
    func tellFailure() {
        guard let failure, canvas?.canTellFailure == true else { return }
        self.failure = nil
        // What a field can put right goes there. An occupied folder has a question of its own.
        if FieldProblem(failure.problem) != nil, !needsQuestion(failure.problem, failure.plan) { return goBack(to: failure) }
        let content = DialogContent.notCreated(failure.problem, folder: failure.plan.folder, home: environment().home)
        questions.show(content) { [weak self] answer in
            guard let self else { return }
            guard let answer else {
                // Leaving took it away, and the person may still stay.
                if questions.isLeaving { self.failure = failure }
                return
            }
            guard answer == 1, let remedy = WorktreeRemedy(failure.problem) else { return goBack(to: failure) }
            switch remedy {
            case .reveal: environment().revealFolder(failure.plan.folder)
            case .review: reviewFolder(of: failure)
            case .chooseFolder:
                if failure.plan.isNew { reviewFolder(of: failure) } else { goBack(to: failure) }
                chooseFolder()
            }
        }
        // The person asked for the worktree a while ago, and may be anywhere. VoiceOver alone would only read the button.
        environment().announceError(content.title + ". " + content.text)
    }

    /// To where the person asked for it, with everything as it was.
    private func goBack(to failure: Failure) {
        draft = failure.draft
        if failure.plan.isNew { showForm() } else { showList() }
    }

    /// Only the form has the folder. The one of a branch that exists goes there as it was asked.
    private func reviewFolder(of failure: Failure) {
        draft = failure.draft
        if !failure.plan.isNew { draft?.writeFolder(failure.draft.shown(failure.plan.folder)) }
        showForm(startingAt: .folder)
    }

    // MARK: On the screen

    /// Shows what is filled in and what the service said. Also when what the canvas knows of the worktrees changes.
    func sync() {
        guard let draft else { return }
        if let form {
            let before = form.state.problem
            form.show(formState(draft))
            if let problem = form.state.problem, problem != before { environment().announce(problem.text) }
        }
        if let list {
            let before = list.state.footer
            list.show(listState(draft))
            if case .problem(let text)? = list.state.footer, list.state.footer != before { environment().announce(text) }
        }
    }

    private func formState(_ draft: WorktreeDraft) -> WorktreeFormState {
        var state = WorktreeFormState(
            base: draft.base.title, bases: [draft.base], name: draft.name, folder: draft.shownFolder,
            problem: FieldProblem(problem), isReady: problem == nil && !isStarting
        )
        if case .branches(let all, let isTruncated)? = branches {
            let known = all.map { WorktreePlan.Base.branch($0.name) }
            state.bases = known.contains(draft.base) ? known : [draft.base] + known
            state.isTruncated = isTruncated
        }
        return state
    }

    private func listState(_ draft: WorktreeDraft) -> BranchListState {
        var state = BranchListState(selected: draft.existing, confirm: "Nova branch")
        switch branches {
        case .branches(let all, let isTruncated)?:
            state.content = .rows(
                all.map { .init(branch: $0.name, place: canvas?.place(of: $0) ?? .free) }, isTruncated: isTruncated
            )
        case .unreadable?: state.content = .unreadable
        case nil: state.content = .loading
        }
        let rows = state.rows
        switch rows.first(where: { $0.branch == draft.existing })?.place {
        case .free:
            state.confirm = "Abrir branch"
            // The button also leads to another folder, when the only thing wrong is that one.
            let isPossible = problem == nil || FieldProblem(problem)?.field == .folder
            state.isReady = isPossible && !isStarting
            state.footer = draft.existing.map { .folder(CleanName.withoutControls(draft.shown(draft.folder(for: $0)))) }
        case .area(let worktree, _):
            state.confirm = "Ir para a área"
            state.footer = .folder(CleanName.withoutControls(draft.shown(worktree.path)))
        case .elsewhere(_, let folder): state.footer = .folder(CleanName.withoutControls(draft.shown(folder)))
        case .unknown, nil: break
        }
        if let text = FieldProblem(problem)?.text {
            state.footer = .problem(text)
        } else if state.confirm == "Nova branch", !rows.isEmpty, !rows.contains(where: { $0.place == .free }) {
            state.footer = .warning("Todas as branches estão em uso.")
        }
        return state
    }
}
