import NexoProtocol

/// The question on the canvas, about a terminal, a project or the whole app, or the form that covers it. There is never more
/// than one: another that was open goes away without an answer.
@MainActor
final class QuestionBoard {
    /// The project on the screen. It has the keyboard back when the question ends.
    weak var canvas: CanvasController?
    weak var updates: UpdateFlow?
    var onAvailable: (() -> Void)?
    /// The question about leaving comes first, and until it is over nothing else is asked.
    var isLeaving = false
    /// The window is closing, and there is nobody to ask anymore.
    var isClosed = false
    var canAsk: Bool { !isLeaving && !isClosed }
    private let canvasView: CanvasView
    private var onAnswer: ((Int?) -> Void)?

    init(canvasView: CanvasView) {
        self.canvasView = canvasView
    }

    /// `onAnswer` gets the position of the button, or `nil` when the question went away or could not be asked.
    func show(_ content: DialogContent, over frameView: TerminalFrameView? = nil, onAnswer: @escaping (Int?) -> Void) {
        if !canAsk { onAnswer(nil) } else { present(content, over: frameView, onAnswer: onAnswer) }
    }

    /// Covers the canvas with this until `answer`. `onGone` comes when it leaves, whatever took it away, and also when it could
    /// not come.
    func show(_ view: ModalView, onGone: @escaping () -> Void) { ask(view) { _ in onGone() } }

    /// A question with a view of its own, which gives its answers to `answer`.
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
        let view = DialogView(content, theme: canvasView.theme) { [weak self] in self?.answer($0) }
        present(view, over: frameView, onAnswer: onAnswer)
    }

    private func present(_ view: ModalView, over frameView: TerminalFrameView?, onAnswer: @escaping (Int?) -> Void) {
        answer(nil)
        canvas?.questionOpened(over: frameView)
        self.onAnswer = onAnswer
        canvasView.show(dialog: view)
        canvas?.keyboardMoved()
    }

    func answer(_ button: Int?) {
        guard let onAnswer else { return }
        self.onAnswer = nil
        canvasView.show(dialog: nil)
        canvas?.questionClosed()
        onAnswer(button)
    }
}
