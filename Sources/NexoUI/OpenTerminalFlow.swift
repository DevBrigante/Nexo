import Foundation
import NexoCanvas

/// What the person wants in a terminal they have just drawn.
struct TerminalOpening: Equatable {
    /// `nil` follows what is open in it.
    var title: String?
    /// `nil` is the look of Nexo.
    var style: TerminalAppearance?
    /// Goes into the shell once, as if typed. It is never saved.
    var input: Data?
}

/// Asks what opens in a new terminal, or does what the person said to always do. The same for all the projects.
@MainActor
final class OpenTerminalFlow {
    private let canvasView: CanvasView
    private let questions: QuestionBoard
    private let notices: NoticeBoard
    private let environment: () -> WindowEnvironment
    private lazy var file = TerminalPresetFile(base: environment().base)
    /// What opens without a question. `nil` is to ask.
    private(set) lazy var preset = file.read()

    init(canvasView: CanvasView, questions: QuestionBoard, notices: NoticeBoard, environment: @escaping () -> WindowEnvironment) {
        self.canvasView = canvasView
        self.questions = questions
        self.notices = notices
        self.environment = environment
    }

    /// `onAnswer` gets `nil` when the person gave up. `asking` is for a question even when there is a preset.
    func open(in folder: String, asking: Bool, onAnswer: @escaping (TerminalOpening?) -> Void) {
        let environment = environment()
        guard environment.asksWhatToOpen else { return onAnswer(TerminalOpening()) }
        if !asking, let preset {
            // The command comes from the code, and never from the file.
            onAnswer(TerminalOpening(input: try? TerminalCommand.input(preset.command)))
            return tell(.opensAlways(preset))
        }
        var answer: OpenTerminalDialog.Answer?
        weak var shown: OpenTerminalDialog?
        let dialog = OpenTerminalDialog(
            saved: preset, folder: folder, shellName: environment.shellName(), clipboard: environment.clipboard,
            theme: canvasView.theme
        ) { [weak questions] in
            answer = $0
            questions?.answer(0, from: shown)
        }
        dialog.announce = { environment.announceError($0) }
        shown = dialog
        // Whatever takes the question away without an answer gives up the area too.
        questions.ask(dialog) { [weak self] _ in
            onAnswer(answer?.opening)
            if let answer { self?.remember(answer.later) }
        }
    }

    private func remember(_ later: OpenTerminalDialog.Later) {
        switch later {
        case .asBefore: break
        case .ask:
            if let preset, !forget() { tell(.stillOpens(preset)) }
        case .always(let chosen):
            guard chosen != preset else { return }
            dismiss()
            if file.write(chosen) {
                preset = chosen
                tell(.opensAlways(chosen))
            } else {
                tell(.presetNotSaved)
            }
        }
    }

    /// Whether every drawing asks, as the menu shows it.
    var asksAlways: Bool { preset == nil }

    /// The person took it back, in the notice or in the menu: the next drawing asks. While the choice is still on the disk it is still
    /// what opens, and they hear that.
    func askAgain() {
        guard let preset else { return }
        tell(forget() ? .asksWhatToOpen : .stillOpens(preset))
    }

    /// False when the disk did not let go of it, and then nothing changes.
    private func forget() -> Bool {
        dismiss()
        guard file.write(nil) else { return false }
        preset = nil
        return true
    }

    private func dismiss() {
        notices.dismiss {
            switch $0 {
            case .opensAlways, .stillOpens, .asksWhatToOpen: true
            default: false
            }
        }
    }

    /// A note that the person can still take back keeps its place, and this waits for it.
    private func tell(_ notice: CanvasNotice) { notices.notifyInTurn(notice, asked: nil) }
}
