import Foundation
import NexoProtocol

/// Makes the worktrees of one project: the form, the lists of the branches and of the files, and what went wrong. The service
/// does the work, and `CanvasController` has the area. What the person filled in stays here while the form is closed.
@MainActor
final class WorktreeCreator {
    weak var canvas: CanvasController?
    private(set) var draft: WorktreeDraft?
    /// Never two of these.
    private(set) var form: WorktreeFormView?
    private(set) var list: BranchListView?
    /// The list came by itself, and giving it up does not go to the form.
    private var isListAlone = false
    /// What the person had filled in when the list came by itself, which has nothing to do with it.
    private var draftOfForm: WorktreeDraft?
    private(set) var files: LocalFilesView?
    /// What `files` shows, and for which plan.
    private var shownFiles: LocalFilesChoice.List?
    /// The list the service keeps for this form, also when nothing of it was chosen.
    private var keptFiles: UUID?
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
    /// The same, for the files without a commit. The service stops looking, too.
    private(set) var readingOfFiles: Task<Void, Never>?
    private(set) var countingFiles: Task<Void, Never>?
    private var fileCount = LocalFilesOption.Count.counting
    private(set) var isPicking = false
    /// The service has one of this window to make. Another waits for the person to ask again.
    private(set) var isMaking = false
    /// What the person still has to hear, in the order it came. See `CanvasController.tellFailure`.
    private var failures: [Failure] = []
    var turn: Int? { failures.first?.turn }

    private struct Failure {
        let turn: Int
        let problem: WorktreeProblem
        let plan: WorktreePlan
        let draft: WorktreeDraft
        let leavesWorktree: Bool
        /// Of one that was to take files with it, where that makes a difference.
        var copy: CopyFailure?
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

    private func showForm(startingAt field: WorktreeField = .branch, because found: WorktreeProblem? = nil) {
        guard draft != nil else { return }
        let view = WorktreeFormView(theme: canvasView.theme, clipboard: environment().clipboard) { [weak self] in self?.act($0) }
        view.firstField = field
        form = view
        problem = found
        needsName = false
        // The list just read this source. Its total takes precedence, even when nothing was picked.
        let preview = shownFiles?.preview
        fileCount = preview.map(count(in:)) ?? .counting
        // The keyboard finds what is written.
        sync()
        questions.show(view) { [weak self, weak view] in
            guard let self, form === view else { return }
            form = nil
            leave()
        }
        guard form === view else { return }
        if preview == nil { countFiles() }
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
            leave()
        }
        guard list === view else { return }
        problem = nil
        chooseBranch()
        sync()
        readBranches()
        canvas?.worktrees.refresh()
        check()
    }

    /// The files that may go with what the form has. They were looked at before, or the service does it now. `because` says why
    /// the person has to choose again.
    private func showFiles(because notice: String? = nil) {
        guard let draft, let plan = draft.newPlan else { return }
        let view = LocalFilesView(theme: canvasView.theme) { [weak self] in self?.act($0) }
        view.onAnnounce = { [weak self] in self?.environment().announce($0) }
        let known = notice == nil && !draft.needsFilesReview ? draft.files : nil
        view.show(filesState(of: plan, content: .waiting, notice: notice))
        files = view
        shownFiles = nil
        questions.show(view) { [weak self, weak view] in
            guard let self, files === view else { return }
            files = nil
            shownFiles = nil
            leave()
        }
        guard files === view else { return }
        if let notice { environment().announce(notice) }
        if let known, let list = known.list { return show(list, picked: known.picked) }
        readFiles(plan)
    }

    /// Nothing that is still to be answered matters any more. Without another of the three in its place, neither do the files.
    private func leave() {
        lookup?.cancel()
        isStarting = false
        readingOfBranches?.cancel()
        readingOfFiles?.cancel()
        countingFiles?.cancel()
        if form == nil, list == nil, files == nil { giveUpFiles() }
    }

    /// The service keeps few lists, for all windows. What was chosen of this one has to be chosen again.
    private func giveUpFiles() {
        guard let ticket = keptFiles else { return }
        keptFiles = nil
        draft?.files?.forget()
        release(ticket)
    }

    private func release(_ ticket: UUID) {
        guard let client = connection.client else { return }
        Task { await client.releaseLocalFiles(ticket) }
    }

    /// The form leaves with the worktree already asked for: its files may go with it, or be there if the person comes back.
    private func closeKeepingFiles() {
        let ticket = keptFiles
        keptFiles = nil
        questions.answer(nil)
        keptFiles = ticket
    }

    // MARK: What the person does

    private func act(_ action: WorktreeFormView.Action) {
        guard form != nil, !isStarting || action == .back else { return }
        switch action {
        case .back:
            // Nobody sees the box when it opens again, and what is in the folder may have changed.
            draft?.files = nil
            questions.answer(nil)
        case .create: create()
        case .useExisting: showList()
        case .chooseFolder: chooseFolder()
        case .chooseFiles: chooseFiles()
        case .retryCount: countFiles(reconnecting: true)
        case .leaveFiles:
            draft?.files = nil
            giveUpFiles()
            sync()
        case .start(let base):
            draft?.base = base
            countFiles()
            check()
        case .rename(let name):
            questions.updates?.edited()
            draft?.rename(to: name)
            if draft?.isNameBlank == true { needsName = true } else if problem == .blankName { problem = nil }
            sync()
            check(after: environment().typingPause)
        case .writeFolder(let folder):
            questions.updates?.edited()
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

    private func act(_ action: LocalFilesView.Action) {
        guard let files else { return }
        switch action {
        case .back: showForm(startingAt: .files)
        case .retry:
            if let plan = draft?.newPlan { readFiles(plan, reconnecting: true) }
        case .toggle(let id):
            var state = files.state
            state.toggle(id)
            files.show(state)
        case .confirm:
            guard files.state.isReady, let shownFiles else { return }
            let picked = files.state.picked
            // Without any, it is a worktree as any other.
            draft?.files = picked.isEmpty ? nil : LocalFilesChoice(shownFiles, picked: picked)
            showForm(startingAt: .files)
        }
    }

    /// Only with a place to go: the service looks at the files for one worktree, and not for any.
    private func chooseFiles() {
        guard let form, let draft else { return }
        if draft.isNameBlank {
            needsName = true
            check()
        }
        if let problem = form.state.problem { return form.takeKeyboard(in: problem.field) }
        showFiles()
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

    /// Only the source matters. A new name or destination may change the selection, never this reading.
    private func countFiles(reconnecting: Bool = false) {
        countingFiles?.cancel()
        guard let view = form, let draft, case .branch(let branch) = draft.base else {
            fileCount = .unavailable
            return sync()
        }
        fileCount = .counting
        sync()
        countingFiles = Task {
            if reconnecting { await connection.retry() }
            guard !Task.isCancelled else { return }
            let client = connection.client
            let answer = try? await client?.countLocalFiles(project: draft.project, branch: branch)
            guard !Task.isCancelled, view === form else { return }
            fileCount = .init(client === connection.client ? answer : nil, draft)
            sync()
        }
    }

    func serviceLost() {
        guard form != nil, fileCount == .counting else { return }
        countingFiles?.cancel()
        fileCount = .failed(LocalFilesOption.countFailure)
        sync()
    }

    private func count(in preview: LocalFilesPreview) -> LocalFilesOption.Count {
        guard let draft else { return .unavailable }
        let count = LocalFileCount(folder: preview.sourceFolder, available: preview.files.count { $0.isAvailable })
        return .init(.ready(count), draft)
    }

    /// Asks for the files again. What was chosen before is of the former list, which the service takes no more.
    private func readFiles(_ plan: WorktreePlan, reconnecting: Bool = false) {
        guard let view = files else { return }
        readingOfFiles?.cancel()
        draft?.files?.forget()
        shownFiles = nil
        let notice = view.state.notice, delay = environment().openingDelay
        view.show(filesState(of: plan, content: .waiting, notice: notice))
        readingOfFiles = Task {
            // Most of the time there is an answer before anybody could read this.
            let waiting = Task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, view === files, view.state.content == .waiting else { return }
                let state = filesState(of: plan, content: .loading, notice: notice)
                view.show(state)
                if let text = state.message { environment().announce(text) }
            }
            defer { waiting.cancel() }
            if reconnecting { await connection.retry() }
            guard !Task.isCancelled else { return }
            let answer = try? await connection.client?.inspectLocalFiles(plan)
            guard !Task.isCancelled, view === files else {
                // It came when there was no longer anybody to stop it for.
                if case .ready(let preview)? = answer { release(preview.ticket) }
                return
            }
            settle(answer, plan, notice: notice)
        }
    }

    private func settle(_ answer: LocalFilesReport?, _ plan: WorktreePlan, notice: String?) {
        let content: LocalFilesState.Content
        switch answer {
        case .ready(let preview):
            keptFiles = preview.ticket
            return show(.init(plan: plan, preview: preview), notice: notice)
        case .blocked(let problem): content = .init(problem)
        case .git(let problem):
            if avoidFolder(of: plan, after: problem), let plan = draft?.newPlan { return readFiles(plan) }
            // Only the form can put it right. That one it would find right by itself.
            if let field = FieldProblem(problem)?.field, problem != .folderInvalid {
                return showForm(startingAt: field, because: problem)
            }
            content = .init(problem)
        case nil: content = .init(nil as WorktreeProblem?)
        }
        let state = filesState(of: plan, content: content)
        files?.show(state)
        if let text = state.message { environment().announce(text) }
    }

    private func show(_ list: LocalFilesChoice.List, picked: Set<UUID> = [], notice: String? = nil) {
        shownFiles = list
        var state = filesState(of: list.plan, content: .files(list.preview), notice: notice)
        state.picked = picked
        files?.show(state)
        if let text = state.message ?? state.footer?.text { environment().announce(text) }
    }

    private func filesState(
        of plan: WorktreePlan, content: LocalFilesState.Content, notice: String? = nil
    ) -> LocalFilesState {
        LocalFilesState(
            source: plan.origin ?? "", target: WorktreePresentation.cleanBranch(plan.branch), content: content, notice: notice
        )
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
        // Without what was chosen it would not be what the person asked for. The form says so.
        guard form == nil || !filesOption(draft).needsReview else { return }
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
            closeKeepingFiles()
            fail(problem, plan, draft, isExpected: true)
        }
    }

    private func start(_ plan: WorktreePlan, _ draft: WorktreeDraft) {
        closeKeepingFiles()
        guard !isMaking, let client = connection.client else {
            return fail(isMaking ? .gitBusy : .interrupted, plan, draft, isExpected: true)
        }
        isMaking = true
        if self.draft == draft { self.draft = nil }
        canvas?.startMaking(plan)
        let chosen = plan.isNew ? draft.files : nil
        // The service takes the list only once, however it goes. A worktree without files has no use for it.
        if chosen != nil { keptFiles = nil } else { giveUpFiles() }
        var rest = draft
        rest.files?.forget()
        Task { [rest] in
            let outcome: WorktreeOutcome
            var copy: CopyFailure?
            do {
                if let list = chosen?.list, let ids = chosen?.ids, !ids.isEmpty {
                    let answer = try await client.createWorktreeWithFiles(plan, ticket: list.preview.ticket, fileIDs: ids)
                    outcome = answer.outcome
                    copy = CopyFailure(answer)
                } else {
                    outcome = try await client.request(.createWorktree(plan), as: WorktreeOutcome.self)
                }
            } catch where chosen != nil {
                outcome = .failed(.interrupted, leavesWorktree: true)
                copy = .unknown
            } catch NexoError.channelClosed {
                outcome = .failed(.interrupted, leavesWorktree: true)
            } catch {
                outcome = .failed(.other, leavesWorktree: true)
            }
            isMaking = false
            defer { questions.onAvailable?() }
            let made: Worktree? = if case .created(let worktree) = outcome { worktree } else { nil }
            canvas?.finishMaking(made)
            // Also after a failure: only the list says what it left.
            canvas?.worktrees.readAnew()
            if case .failed(let problem, let leavesWorktree) = outcome {
                fail(problem, plan, rest, copy: copy, leavesWorktree: leavesWorktree)
            }
        }
    }

    // MARK: What went wrong

    /// The list has no field for the folder.
    private func needsQuestion(_ problem: WorktreeProblem, _ plan: WorktreePlan) -> Bool {
        problem == .folderOccupied || (!plan.isNew && FieldProblem(problem)?.field == .folder)
    }

    /// `isExpected` when the person is still where it was asked for.
    private func fail(
        _ problem: WorktreeProblem, _ plan: WorktreePlan, _ draft: WorktreeDraft, copy: CopyFailure? = nil,
        leavesWorktree: Bool = false, isExpected: Bool = false
    ) {
        guard let canvas else { return }
        // The person may be filling in another one by now.
        if self.draft == nil { self.draft = draft }
        let turn = canvas.newTurn()
        failures.append(Failure(
            turn: turn, problem: problem, plan: plan, draft: draft, leavesWorktree: leavesWorktree, copy: copy
        ))
        canvas.tellFailure(expecting: isExpected ? turn : nil)
    }

    /// The first one. The canvas knows when.
    func tellFailure() {
        guard !failures.isEmpty else { return }
        let failure = failures.removeFirst()
        if let copy = failure.copy { return tell(copy, of: failure) }
        // What a field can put right goes there. An occupied folder has a question of its own.
        if FieldProblem(failure.problem) != nil, !needsQuestion(failure.problem, failure.plan) { return goBack(to: failure) }
        let content = DialogContent.notCreated(
            failure.problem, folder: failure.plan.folder, home: environment().home, leavesWorktree: failure.leavesWorktree
        )
        questions.show(content) { [weak self] answer in
            guard let self else { return }
            guard let answer else {
                // Leaving took it away, and the person may still stay.
                if questions.isLeaving { failures.insert(failure, at: 0) } else { giveUpFiles() }
                return
            }
            guard answer == 1, let remedy = WorktreeRemedy(failure.problem, leavesWorktree: failure.leavesWorktree)
            else { return goBack(to: failure) }
            switch remedy {
            case .reveal:
                giveUpFiles()
                environment().revealFolder(failure.plan.folder)
            case .review: reviewFolder(of: failure)
            case .chooseFolder:
                if failure.plan.isNew { reviewFolder(of: failure) } else { goBack(to: failure) }
                chooseFolder()
            }
        }
        // The person asked for the worktree a while ago, and may be anywhere. VoiceOver alone would only read the button.
        environment().announceError(content.title + ". " + content.text)
    }

    private func tell(_ copy: CopyFailure, of failure: Failure) {
        guard let content = copy.question else {
            draft = failure.draft
            if case .refused(let text) = copy { showFiles(because: text) }
            return
        }
        questions.show(content) { [weak self] answer in
            guard let self else { return }
            guard let answer else {
                // As below, leaving took it away.
                if questions.isLeaving { failures.insert(failure, at: 0) }
                return
            }
            if answer == 1 { environment().revealFolder(failure.plan.folder) } else { goBack(to: failure) }
        }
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
            let before = form.state
            form.show(formState(draft))
            if let problem = form.state.problem, problem != before.problem { environment().announce(problem.text) }
            if let warning = form.state.files.warning, warning != before.files.warning { environment().announce(warning) }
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
            problem: FieldProblem(problem), files: filesOption(draft)
        )
        state.isReady = problem == nil && !isStarting && !state.files.needsReview
        if case .branches(let all, let isTruncated)? = branches {
            let known = all.map { WorktreePlan.Base.branch($0.name) }
            state.bases = known.contains(draft.base) ? known : [draft.base] + known
            state.isTruncated = isTruncated
        }
        return state
    }

    private func filesOption(_ draft: WorktreeDraft) -> LocalFilesOption {
        var option = LocalFilesOption(count: fileCount)
        if let files = draft.files {
            if let list = files.list, !draft.needsFilesReview {
                if fileCount != .unavailable { option.count = count(in: list.preview) }
                option.choice = .on(count: files.ids.count)
            } else {
                option.choice = .review
            }
        }
        return option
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
