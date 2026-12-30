import Foundation
import NexoProtocol

/// What the window tells `HandoffFlow`.
@MainActor
protocol HandoffWindow: AnyObject {
    /// The one whose terminals the person sees, or is about to see.
    var projectOnScreen: UUID? { get }
    func name(ofProject id: UUID) -> String?
    /// The one that gets what the person types. `nil` with the keyboard anywhere else.
    var terminalInFocus: TerminalID? { get }
    /// Whether nothing is on the canvas, or about to be, that a question would take the place of. A panel is not in the way: the
    /// keyboard is in it, and not in a terminal. One that is expected comes after a click, which ended whatever was going on.
    func canAskAboutHandoff(isExpected: Bool) -> Bool
    /// Whether a notice would be seen.
    var canTellAboutHandoff: Bool { get }
    func enter(_ project: UUID) async
    /// Brings this terminal into view and gives it the keyboard. False when it is not on the canvas.
    func bringToFocus(_ terminal: TerminalID) -> Bool
}

/// Takes to the person what the agents wait for, and what Nexo refused to them. The service is who knows of both, and tells
/// `ServiceConnection`. Here it is only decided when each one shows, and how.
///
/// A question comes by itself, and not because of something the person did. It never takes the place of another one, and only
/// comes over the terminal that it is about, with the keyboard there and nobody writing. In any other case it is a notice that
/// waits: neither the canvas nor the keyboard moves before the person asks for it.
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
    /// Those that became a notice, each one with its own. They only come back after a click there.
    private var postponed: [(question: HandoffQuestion, notice: CanvasNotice)] = []
    /// The person asked to see this one, which the canvas could not show yet.
    private var expected: UUID?
    /// The last notice that the person clicked. Its project may still be on its way.
    private var clicked: UUID?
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
        for item in postponed where !open.contains(item.question) { notices.dismiss(item.notice) }
        postponed.removeAll { !open.contains($0.question) }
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
        // The person may be in another project than when each one came.
        for index in postponed.indices {
            let notice = notice(for: postponed[index].question)
            notices.update(postponed[index].notice, to: notice)
            postponed[index].notice = notice
        }
        showNext()
        if shown == nil { tellRefusal() }
    }

    private func showNext() {
        guard shown == nil, let window else { return }
        for question in connection.handoffs {
            guard let project = project(of: question.terminal) else { continue }
            let isOnScreen = project == window.projectOnScreen
            if question.id == expected {
                if !isOnScreen {
                    // The person went somewhere else meanwhile, and the notice is still there.
                    expected = nil
                } else if window.canAskAboutHandoff(isExpected: true), window.bringToFocus(question.terminal) {
                    return show(question)
                }
            } else if !postponed.contains(where: { $0.question == question }) {
                if !isOnScreen {
                    postpone(question)
                } else if window.canAskAboutHandoff(isExpected: false) {
                    if window.terminalInFocus == question.terminal, !questions.isWriting { return show(question) }
                    postpone(question)
                }
            }
        }
    }

    private func notice(for question: HandoffQuestion) -> CanvasNotice {
        let project = project(of: question.terminal)
        let isOnScreen = project == nil || project == window?.projectOnScreen
        return .handoffWaiting(question, project: isOnScreen ? nil : project.flatMap { window?.name(ofProject: $0) })
    }

    private func postpone(_ question: HandoffQuestion) {
        let notice = notice(for: question)
        postponed.append((question, notice))
        notices.notify(notice)
    }

    private func show(_ question: HandoffQuestion) {
        expected = nil
        shown = question
        if let index = postponed.firstIndex(where: { $0.question == question }) {
            notices.dismiss(postponed.remove(at: index).notice)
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
        clicked = question.id
        if project != window?.projectOnScreen { await window?.enter(project) }
        // The folder of the project may be gone, and the person already knows of it. Or this is not what they want anymore.
        guard clicked == question.id, connection.handoffs.contains(question), project == window?.projectOnScreen else { return }
        expected = question.id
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
        guard notices.temporary == nil, window.canTellAboutHandoff else { return }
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
