import Foundation
import NexoProtocol

/// An integration, and the comparison it was asked in.
struct ComparedIntegration {
    let request: WorktreeCompareRequest
    let plan: WorktreeIntegrationPlan
    let diff: WorktreeDiff
}

/// The person resolves the conflicts of one integration. What was chosen is only here, and nothing is written before the end:
/// giving up is only forgetting this.
@MainActor
final class ConflictResolver {
    let integration: ComparedIntegration
    private(set) var view: WorktreeConflictView!
    /// The person gave up, or something else took the place of this.
    var onGone: () -> Void = {}
    /// The person wants to end the integration with these choices.
    var onFinish: (ResolvedIntegration) -> Void = { _ in }
    /// A file could not be read, and the person has to know why.
    var onProblem: (IntegrationOutcome) -> Void = { _ in }
    /// On the canvas now.
    private(set) var isShown = false
    /// It left for a question about it, and comes back.
    private var isComingBack = false
    /// One at a time: whoever goes through the files with the arrows would leave the service one for each.
    private var reading: Task<Void, Never>?
    /// The person was told why the selected file has nothing to show.
    private var couldNotRead = false

    private let canvasView: CanvasView
    private let connection: ServiceConnection
    private let questions: QuestionBoard
    private let environment: () -> WindowEnvironment

    init(
        _ integration: ComparedIntegration, files: [ConflictFile], canvasView: CanvasView, connection: ServiceConnection,
        questions: QuestionBoard, environment: @escaping () -> WindowEnvironment
    ) {
        self.integration = integration
        self.canvasView = canvasView
        self.connection = connection
        self.questions = questions
        self.environment = environment
        view = WorktreeConflictView(
            state: WorktreeConflictState(integration.request, conflicts: files, diff: integration.diff), theme: canvasView.theme
        ) { [weak self] in self?.act($0) }
        view.onAnnounce = { [weak self] in self?.environment().announce($0) }
    }

    /// Comes to the canvas, or back to it, with everything that was chosen.
    func appear() {
        isComingBack = false
        // The theme may have changed while it was away.
        view.apply(canvasView.theme)
        isShown = true
        questions.show(view) { [weak self] in self?.left() }
        guard isShown else { return }
        view.returnKeyboard()
        read()
    }

    private func left() {
        isShown = false
        // The question about leaving may end with the person staying.
        if !isComingBack, !questions.isLeaving { onGone() }
    }

    /// Leaves for a question of someone else, who calls `appear` after it.
    func stepAside() {
        isComingBack = true
        if isShown { questions.answer(nil) }
    }

    func announce() {
        environment().announce("Resolver conflito. \(view.state.counter.text)")
    }

    private func update(_ change: (inout WorktreeConflictState) -> Void) {
        var state = view.state
        change(&state)
        view.show(state)
    }

    /// Whether the service has these choices, or another integration of this project.
    func show(isIntegrating: Bool, isUnanswered: Bool) {
        update {
            $0.isIntegrating = isIntegrating
            $0.isUnanswered = isUnanswered
        }
    }

    // MARK: What the person does

    private func act(_ action: WorktreeConflictView.Action) {
        let state = view.state
        switch action {
        case .abort:
            // What is being written goes to its end, and the person hears how it went.
            guard !state.isIntegrating else { return }
            ask(.abortIntegration) { $0.onGone() }
        case .proceed:
            guard state.canProceed else { return }
            ask(.resolved(source: state.sourceBranch, target: state.targetBranch)) { $0.finish() }
        case .select(let index):
            guard state.files.indices.contains(index) else { return }
            couldNotRead = false
            if index != state.selectedIndex {
                update {
                    $0.selectedIndex = index
                    $0.text = nil
                }
            }
            read()
        case .choose(let side):
            guard state.canChoose else { return }
            choose(side)
        case .review:
            guard state.canReview else { return }
            choose(nil)
        }
    }

    private func choose(_ side: ConflictChoice.Side?) {
        guard let path = view.state.selectedConflict?.pathBytes else { return }
        questions.updates?.edited()
        update { $0.choices[path] = side }
        environment().announce(view.state.counter.text)
    }

    private func ask(_ content: DialogContent, onConfirm: @escaping (ConflictResolver) -> Void) {
        guard isShown else { return }
        view.keepKeyboard()
        isComingBack = true
        questions.show(content) { [weak self] answer in
            guard let self else { return }
            if answer == 1 { return onConfirm(self) }
            if answer != nil { return appear() }
            // Something took the question away. After the one about leaving, the person may stay.
            if !questions.isLeaving { onGone() }
        }
    }

    private func finish() {
        let choices = view.state.files.compactMap(\.conflict).compactMap { file in
            view.state.choices[file.pathBytes].map { ConflictChoice(path: file.pathBytes, side: $0) }
        }
        guard view.state.canProceed else { return appear() }
        onFinish(ResolvedIntegration(plan: integration.plan, choices: choices))
    }

    // MARK: Files

    /// What is in the selected file, unless it is already here. The answer of one that is not selected any more is not shown.
    private func read() {
        guard reading == nil, !couldNotRead, view.state.text == nil, let path = view.state.selectedConflict?.pathBytes else { return }
        let query = ConflictQuery(plan: integration.plan, path: path)
        reading = Task { [weak self, connection] in
            let report = try? await connection.connect()?.readConflict(query)
            self?.arrived(report, of: path)
        }
    }

    private func arrived(_ report: ConflictReport?, of path: Data) {
        reading = nil
        guard view.state.selectedConflict?.pathBytes == path, view.state.text == nil else { return read() }
        let problem: IntegrationOutcome
        switch report {
        case .text(let text)?: return update { $0.text = text }
        case .headChanged(let branch, let commit)?: problem = .headChanged(branch: branch, currentCommit: commit)
        case .sourceChanged(let branch, let commit)?: problem = .sourceChanged(branch: branch, currentCommit: commit)
        case .problem(let found)?: problem = .problem(found)
        case nil: problem = .problem(.failed)
        }
        // Behind a question, or with the integration on its way, it is read again when this comes back.
        guard isShown, !view.state.isIntegrating else { return }
        couldNotRead = true
        view.keepKeyboard()
        onProblem(problem)
    }
}
