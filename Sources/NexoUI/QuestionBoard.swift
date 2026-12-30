import NexoProtocol

/// The question on the canvas, about a terminal, a project or the whole app, or the form that covers it. There is never more
/// than one: another that was open goes away without an answer.
@MainActor
final class QuestionBoard {
    /// The project on the screen. It has the keyboard back when the question ends.
    weak var canvas: CanvasController?
    weak var updates: UpdateFlow?
    var onEdit: (() -> Void)?
    var onAvailable: (() -> Void)?
    /// The question about leaving comes first, and until it is over nothing else is asked.
    var isLeaving = false
    /// The window is closing, and there is nobody to ask anymore.
    var isClosed = false
    var canAsk: Bool { !isLeaving && !isClosed }
    var now: () -> ContinuousClock.Instant = { .now }
    private var lastEdit: ContinuousClock.Instant?
    /// This recently, a question that came by itself could get an answer that was meant for what the person was writing.
    static let writingPause = Duration.seconds(3)
    var isWriting: Bool { lastEdit.map { now() - $0 < Self.writingPause } ?? false }
    private let canvasView: CanvasView
    private var onAnswer: ((Int?) -> Void)?

    init(canvasView: CanvasView) {
        self.canvasView = canvasView
    }

    /// The person wrote something, in a terminal or anywhere else in the window, or changed the canvas.
    func edited() {
        lastEdit = now()
        updates?.edited()
        onEdit?()
    }

    /// `onAnswer` gets the position of the button, or `nil` when the question went away or could not be asked.
    func show(_ content: DialogContent, over frameView: TerminalFrameView? = nil, onAnswer: @escaping (Int?) -> Void) {
        if !canAsk { onAnswer(nil) } else { present(content, over: frameView, onAnswer: onAnswer) }
    }

    /// Covers the canvas with this until `answer`. `onGone` comes when it leaves, whatever took it away, and also when it could
    /// not come.
    func show(_ view: ModalView, onGone: @escaping () -> Void) { ask(view) { _ in onGone() } }

    /// A question with a view of its own, which gives its answers to `answer(_:from:)`.
    func ask(_ view: ModalView, onAnswer: @escaping (Int?) -> Void) {
        if !canAsk { onAnswer(nil) } else { present(view, over: nil, onAnswer: onAnswer) }
    }

    func ask(_ content: DialogContent) async -> Int? {
        await withCheckedContinuation { continuation in show(content) { continuation.resume(returning: $0) } }
    }

    func askAboutLeaving(_ content: DialogContent) async -> Int? {
        await withCheckedContinuation { continuation in
            present(content, over: nil) { continuation.resume(returning: $0) }
        }
    }

    private func present(_ content: DialogContent, over frameView: TerminalFrameView?, onAnswer: @escaping (Int?) -> Void) {
        weak var asked: DialogView?
        let view = DialogView(content, theme: canvasView.theme) { [weak self] in self?.answer($0, from: asked) }
        asked = view
        present(view, over: frameView, onAnswer: onAnswer)
    }

    private func present(_ view: ModalView, over frameView: TerminalFrameView?, onAnswer: @escaping (Int?) -> Void) {
        answer(nil)
        canvas?.questionOpened(over: frameView)
        self.onAnswer = onAnswer
        canvasView.show(dialog: view)
        canvas?.keyboardMoved()
    }

    /// What a button says is of its own question. One that already left has no say in what came after it.
    func answer(_ button: Int, from view: ModalView?) {
        if let view, view === canvasView.modal { answer(button) }
    }

    func answer(_ button: Int?) {
        guard let onAnswer else { return }
        self.onAnswer = nil
        canvasView.show(dialog: nil)
        canvas?.questionClosed()
        onAnswer(button)
    }
}
