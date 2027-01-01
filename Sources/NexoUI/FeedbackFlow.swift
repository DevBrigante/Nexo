import AppKit
import NexoFeedback
import NexoProtocol

/// Sends what the person wants to tell about Nexo. What they wrote stays here, in memory, until it arrives or they give it up:
/// something else may take the form away, and it comes back as it was.
@MainActor
final class FeedbackFlow {
    private let canvasView: CanvasView
    private let questions: QuestionBoard
    private let environment: () -> WindowEnvironment
    private(set) var state = FeedbackState()
    private(set) weak var view: FeedbackView?
    private var ids = FeedbackIdempotency()
    /// Counts the attempts and the pictures. The answer to one that was given up is for nobody.
    private var attempt = 0, reading = 0
    private var sending: Task<Void, Never>?
    /// Ends the wait for a picture that takes too long.
    private var readingLimit: Task<Void, Never>?
    /// Then VoiceOver goes back to it. From the menu bar, whatever had the keyboard has it back, and nothing else happens.
    private(set) var cameFromButton = false
    private var isChoosing = false
    private var isAskingToLeave = false

    /// Of the window, with the form out of the way.
    lazy var takePicture: @MainActor () -> Picture? = { [canvasView] in canvasView.picture() }

    init(canvasView: CanvasView, questions: QuestionBoard, environment: @escaping () -> WindowEnvironment) {
        self.canvasView = canvasView
        self.questions = questions
        self.environment = environment
    }

    var hasDraft: Bool { !state.draft.isEmpty }

    func open(fromButton: Bool) {
        guard canvasView.canOpenFeedback, questions.canAsk else { return }
        cameFromButton = fromButton
        present()
    }

    private func present() {
        let environment = environment()
        state.origin = environment.feedbackOrigin
        let form = FeedbackView(theme: canvasView.theme, clipboard: environment.clipboard) { [weak self] in self?.act($0) }
        form.pictureOnClipboard = environment.pictureOnClipboard
        form.show(state)
        view = form
        canvasView.isFeedbackOpen = true
        questions.ask(form) { [weak self, weak form] answer in
            guard let self, view === form else { return }
            view = nil
            canvasView.isFeedbackOpen = false
            if state.phase == .sent { forget() }
            // Closed by the person, and not by whatever came next.
            if answer != nil, cameFromButton { canvasView.returnToFeedbackButton() }
        }
    }

    private func act(_ action: FeedbackView.Action) {
        switch action {
        case .close: close()
        case .send: send()
        case .another:
            forget()
            refresh()
        case .title(let text): edit { $0.title = text }
        case .description(let text): edit { $0.description = text }
        case .capture: capture()
        case .choose: choose()
        case .take(let picture): take(picture)
        case .removePrint: change {
            $0.print = nil
            $0.draft.attachment = nil
        }
        case .dismissProblem: change { $0.printProblem = nil }
        }
    }

    private func refresh() { view?.show(state) }

    private func change(_ change: (inout FeedbackState) -> Void) {
        guard state.phase == .editing else { return }
        change(&state)
        refresh()
    }

    private func edit(_ write: (inout FeedbackDraft) -> Void) {
        questions.edited()
        change { write(&$0.draft) }
    }

    /// As if nothing had been written.
    private func forget() {
        attempt += 1
        reading += 1
        sending?.cancel()
        sending = nil
        readingLimit?.cancel()
        readingLimit = nil
        state = FeedbackState(origin: state.origin)
        ids.finish()
    }

    // MARK: Leaving

    private func close() {
        switch state.phase {
        case .sending: stopWaiting()
        case .sent: questions.answer(0, from: view)
        case .editing where !hasDraft:
            let form = view
            forget()
            questions.answer(0, from: form)
        case .editing:
            questions.show(.discardFeedback(state.draft)) { [weak self] in self?.answered($0) }
        }
    }

    /// The question about what was written took the place of the form. Whatever takes that one away leaves the draft here.
    private func answered(_ button: Int?) {
        switch button {
        case 0: present()
        case nil: break
        default:
            forget()
            if cameFromButton { canvasView.returnToFeedbackButton() }
        }
    }

    /// Whether the app may go, as far as this is concerned. `show` brings the window to where the person sees the question.
    func mayLeave(show: () -> Void) async -> Bool {
        guard hasDraft, state.phase != .sent, !questions.isClosed else { return true }
        guard !isAskingToLeave else { return false }
        isAskingToLeave = true
        defer { isAskingToLeave = false }
        if state.phase == .sending { stopWaiting() }
        show()
        let answer = await questions.ask(.discardFeedback(state.draft))
        answered(answer)
        return answer == 1
    }

    // MARK: Sending

    private func send() {
        guard state.canSend else { return }
        attempt += 1
        let number = attempt, sender = environment().feedbackSender
        let submission = ids.submission(of: state.draft, from: state.origin)
        state.phase = .sending
        state.failure = nil
        // It goes without what was refused.
        state.printProblem = nil
        refresh()
        environment().announce("Enviando feedback…")
        sending = Task { [weak self] in
            let result = await sender.send(submission)
            guard let self, number == attempt else { return }
            finish(result)
        }
    }

    private func finish(_ result: FeedbackResult) {
        sending = nil
        switch result {
        case .sent:
            forget()
            // Without the form there is nobody to close the card that says it.
            state.phase = view == nil ? .editing : .sent
            environment().announce("Feedback enviado. Seu relato foi registrado para análise.")
        case .failed(let error):
            state.phase = .editing
            if error != .cancelled {
                state.failure = error
                let text = FeedbackTexts.failure(error)
                environment().announceError("\(text.strong) \(text.rest)")
            }
        }
        refresh()
    }

    /// The attempt may still arrive, and nothing here says that it did not.
    private func stopWaiting() {
        attempt += 1
        sending?.cancel()
        sending = nil
        state.phase = .editing
        refresh()
    }

    // MARK: The picture

    private func capture() {
        guard state.phase == .editing, let view else { return }
        guard let picture = view.hidden(during: { takePicture() }) else { return refuse(.notCaptured) }
        take(.window(picture))
    }

    private func choose() {
        guard state.phase == .editing, !isChoosing else { return }
        isChoosing = true
        let picker = environment().folderPicker
        Task { [weak self] in
            let path = await picker.pickImage(message: "Escolha uma imagem de até \(FeedbackTexts.limit).", prompt: "Escolher")
            guard let self else { return }
            isChoosing = false
            if let path, view != nil { take(.file(URL(filePath: path, directoryHint: .notDirectory))) }
        }
    }

    /// Looks at it away from the main actor. A disk that does not answer must not keep the rest from being sent.
    private func take(_ incoming: IncomingPrint) {
        guard state.phase == .editing else { return }
        reading += 1
        let number = reading
        change { $0.isReadingPrint = true }
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { PrintPreparation.prepare(incoming) }.value
            self?.took(result, number)
        }
        let limit = environment().printLimit
        // Made here, so that the wait does not keep the picture in memory.
        let problem: PrintProblem = switch incoming {
        case .window: .notCaptured
        case .file(let url): .unknownFormat(name: CleanName.withoutControls(url.lastPathComponent))
        case .data: .unknownFormat(name: PrintPreparation.pastedName)
        }
        readingLimit?.cancel()
        readingLimit = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            self?.took(.failure(problem), number)
        }
    }

    private func took(_ result: Result<PreparedPrint, PrintProblem>, _ number: Int) {
        guard number == reading, state.isReadingPrint else { return }
        reading += 1
        readingLimit?.cancel()
        readingLimit = nil
        state.isReadingPrint = false
        switch result {
        case .success(let print):
            change {
                $0.print = print
                $0.draft.attachment = print.attachment
                $0.printProblem = nil
            }
            environment().announce("Print anexado.")
        case .failure(let problem): refuse(problem)
        }
    }

    /// One that was already there stays.
    private func refuse(_ problem: PrintProblem) {
        change { $0.printProblem = problem }
        environment().announceError(FeedbackTexts.refusal(problem))
    }
}
