import Foundation
import NexoProtocol

/// What the window tells `HandoffFlow`.
@MainActor
protocol HandoffWindow: AnyObject {
    /// The one whose terminals the person sees, or is about to see.
    var projectOnScreen: UUID? { get }
    /// Whether a question fits on the canvas now. One that the person `expects`, after a click, takes the place of a panel.
    func canAskAboutHandoff(isExpected: Bool) -> Bool
    func enter(_ project: UUID) async
}

/// Takes to the person what the agents wait for, and what Nexo refused to them. The service is who knows of both, and tells
/// `ServiceConnection`. Here it is only decided when each one shows, and how.
///
/// A question comes by itself, and not because of something the person did. It never takes the place of another one, and while
/// the person writes, or is in another project, it is a notice that waits.
@MainActor
final class HandoffFlow {
    weak var window: (any HandoffWindow)?
    /// Every one, also those that no notice tells.
    var onRefused: ((HandoffRefusal) -> Void)?
    private let connection: ServiceConnection
    private let questions: QuestionBoard
    private let notices: NoticeBoard
    private let clipboard: () -> any Clipboard
    /// The question on the canvas.
    private var shown: HandoffQuestion?
    /// Those that became a notice, each one with its own.
    private var postponed: [HandoffQuestion] = []
    /// The person asked to see this one, which the canvas could not show yet.
    private var expected: UUID?
    /// Waits for the canvas. Another one takes its place: what they say is nearly the same, and the newest is what matters.
    private var refusal: HandoffRefusal?
    /// About a Codex that Nexo does not follow. `wasThere` once who asked for it was seen in the terminal.
    private var codexNotices: [(notice: CanvasNotice, terminal: TerminalID, asker: Agent?, wasThere: Bool)] = []

    init(
        connection: ServiceConnection, questions: QuestionBoard, notices: NoticeBoard, clipboard: @escaping () -> any Clipboard
    ) {
        self.connection = connection
        self.questions = questions
        self.notices = notices
        self.clipboard = clipboard
        connection.onHandoffsChange = { [weak self] in self?.questionsChanged() }
        connection.onHandoffRefused = { [weak self] in self?.refused($0) }
    }

    /// `nil` for a terminal that is gone.
    private func project(of terminal: TerminalID) -> UUID? { connection.terminals.first { $0.id == terminal }?.project }

    private func isOnScreen(_ terminal: TerminalID) -> Bool {
        project(of: terminal).map { $0 == window?.projectOnScreen } ?? false
    }

    // MARK: Questions

    private func questionsChanged() {
        let open = connection.handoffs
        for question in postponed where !open.contains(question) { notices.dismiss(.handoffWaiting(question)) }
        postponed.removeAll { !open.contains($0) }
        if let expected, !open.contains(where: { $0.id == expected }) { self.expected = nil }
        if let shown, !open.contains(shown) {
            // Nobody waits for it anymore, and nothing the person says now would count.
            self.shown = nil
            questions.answer(nil)
        }
        resume()
    }

    /// The canvas may be free now.
    func resume() {
        guard questions.canAsk else { return }
        showNext()
        if shown == nil { tellRefusal() }
    }

    private func showNext() {
        guard shown == nil, let window else { return }
        for question in connection.handoffs {
            guard let project = project(of: question.terminal) else { continue }
            let isExpected = question.id == expected
            if !isExpected, postponed.contains(question) { continue }
            guard project == window.projectOnScreen else {
                if !isExpected { postpone(question) }
                continue
            }
            guard window.canAskAboutHandoff(isExpected: isExpected) else { continue }
            if !isExpected, questions.isWriting {
                postpone(question)
                continue
            }
            return show(question)
        }
    }

    private func postpone(_ question: HandoffQuestion) {
        postponed.append(question)
        notices.notify(.handoffWaiting(question))
    }

    private func show(_ question: HandoffQuestion) {
        expected = nil
        shown = question
        if postponed.contains(question) {
            postponed.removeAll { $0 == question }
            notices.dismiss(.handoffWaiting(question))
        }
        questions.show(.handoff(question)) { [weak self] answer in
            guard let self, shown == question else { return }
            shown = nil
            // Without an answer something else took its place, as the question about leaving. It comes back after that.
            if let answer { connection.answer(question, allow: answer == 1) }
        }
    }

    /// The person clicked the notice of this one.
    func review(_ question: HandoffQuestion) async {
        guard questions.canAsk, connection.handoffs.contains(question), let project = project(of: question.terminal) else { return }
        expected = question.id
        if project != window?.projectOnScreen { await window?.enter(project) }
        // The folder of the project may be gone, and the person already knows of it.
        if project != window?.projectOnScreen, expected == question.id { expected = nil }
        resume()
    }

    // MARK: What was refused

    /// It says "this terminal", so it is only for the project on the screen.
    private func refused(_ refusal: HandoffRefusal) {
        onRefused?(refusal)
        guard isOnScreen(refusal.terminal) else { return }
        self.refusal = refusal
        resume()
    }

    private func tellRefusal() {
        guard let refusal, let window else { return }
        guard isOnScreen(refusal.terminal) else { return self.refusal = nil }
        guard notices.temporary == nil, window.canAskAboutHandoff(isExpected: false) else { return }
        self.refusal = nil
        notices.notifyForAMoment(.handoffRefused(refusal))
    }

    // MARK: Codex

    /// The Codex that is open in this terminal can go on with what `agent` did there.
    func offerCodex(in terminal: TerminalID, from agent: Agent) {
        show(.codexCanContinue(terminal, from: agent), in: terminal, asker: nil)
    }

    /// `agent` asked for the conversation of a Codex that Nexo did not follow. With `isChecked` false, the version of that Codex
    /// is one that Nexo does not know yet, and there is nothing the person could do.
    func codexNotRecognized(in terminal: TerminalID, askedBy agent: Agent, isChecked: Bool = true) {
        show(isChecked ? .codexUnknown(terminal, to: agent) : .codexUnchecked(terminal, to: agent), in: terminal, asker: agent)
    }

    private func show(_ notice: CanvasNotice, in terminal: TerminalID, asker: Agent?) {
        guard !codexNotices.contains(where: { $0.notice == notice }), project(of: terminal) != nil
        else { return }
        guard notice.action != nil else { return notices.notifyForAMoment(notice) }
        codexNotices.append((notice, terminal, asker, false))
        notices.notify(notice)
        terminalsChanged()
    }

    /// The notice leaves with the terminal, or with who asked.
    func terminalsChanged() {
        for (index, item) in codexNotices.enumerated().reversed() {
            let state = connection.terminals.first { $0.id == item.terminal }
            let isThere = item.asker == nil || state?.agent == item.asker
            if state == nil || item.wasThere && !isThere {
                codexNotices.remove(at: index)
                notices.dismiss(item.notice)
            } else if isThere {
                codexNotices[index].wasThere = true
            }
        }
    }

    /// The person clicked this notice.
    func explain(_ notice: CanvasNotice) {
        guard questions.canAsk else { return }
        codexNotices.removeAll { $0.notice == notice }
        notices.dismiss(notice)
        switch notice {
        case .codexCanContinue(_, let agent): show(.start(from: agent))
        case .codexUnknown(_, let agent): show(.recognize(to: agent))
        default: break
        }
    }

    func show(_ guide: CodexGuide) {
        questions.show(.codex(guide)) { [weak self] answer in
            guard let self, answer == 1 else { return }
            clipboard().text = guide.command
            notices.notifyForAMoment(.commandCopied)
        }
    }
}
