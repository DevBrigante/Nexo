import Foundation
import NexoCanvas
import NexoProtocol

/// What the window tells `WireFlow`.
@MainActor
protocol WireWindow: AnyObject {
    /// `nil` while there is no project on the screen, or its terminals are on their way.
    var canvasOnScreen: CanvasController? { get }
    /// See `HandoffWindow`.
    func bringToFocus(_ terminal: TerminalID) -> Bool
    /// How to open a Codex that Nexo follows.
    func explainCodexConnection()
}

/// The wires of the project on the screen: which ones show, what the person decides about each one, and what they see of what
/// goes through it. Where they are is up to the document, and what may pass is up to `WireService`. Without one, nothing of this
/// is on the canvas.
@MainActor
final class WireFlow {
    weak var window: (any WireWindow)?
    private let canvasView: CanvasView
    private let connection: ServiceConnection
    private let questions: QuestionBoard
    private let notices: NoticeBoard
    private let environment: () -> WindowEnvironment
    private var service: (any WireService)? { environment().wires }

    /// The wire that the panel is about.
    private struct Subject {
        let wire: CanvasWire
        /// The person has not confirmed it, and it is not in the document.
        let isDraft: Bool
        /// It takes the place of one that they disconnected.
        var isReconnecting = false
        /// Who was in its terminals when the panel came. The person decides about these.
        let agents: [UUID: Agent]
    }

    /// Something that a panel or an alert already told. After that, the click on the wire shows the conversation.
    struct Moment: Hashable {
        let question: UUID
        let kind: String
    }

    private var subject: Subject?
    /// The page came by itself, and goes along with what happens. Otherwise the person asked for it.
    private var isFollowing = false
    /// The wire let something through when the page came.
    private var wasOpen = false
    private var shown: Moment?
    private var told: Set<Moment> = []
    /// The last one that was disconnected, while the person does nothing else on the canvas.
    private var left: CanvasWire?
    /// Those that are on their way out.
    private var leaving: Set<UUID> = []

    init(
        canvasView: CanvasView, connection: ServiceConnection, questions: QuestionBoard, notices: NoticeBoard,
        environment: @escaping () -> WindowEnvironment
    ) {
        self.canvasView = canvasView
        self.connection = connection
        self.questions = questions
        self.notices = notices
        self.environment = environment
        canvasView.wiring.onDrop = { [weak self] in self?.join($0, $1) }
        canvasView.onWireClick = { [weak self] in self?.open($0) }
        canvasView.onReconnect = { [weak self] in self?.reconnect() }
        canvasView.onSidePanelGone = { [weak self] in
            guard $0 is WirePanelHostView else { return }
            self?.subject = nil
            self?.refresh()
        }
    }

    func start() {
        service?.onChange = { [weak self] in self?.refresh() }
        refresh()
    }

    // MARK: What is there

    private func state(of terminal: UUID) -> TerminalState? { connection.terminals.first { $0.id.value == terminal } }

    private func name(of terminal: UUID) -> String {
        guard let state = state(of: terminal) else { return "Terminal" }
        return state.agent?.displayName ?? CleanName.clean(state.shell)
    }

    private func agents(of wire: CanvasWire) -> [UUID: Agent] {
        var agents: [UUID: Agent] = [:]
        for terminal in [wire.source, wire.target] { agents[terminal] = state(of: terminal)?.agent }
        return agents
    }

    /// The terminals, the wires or what goes through them changed, or another project came.
    func refresh() {
        guard let service else { return }
        guard let canvas = window?.canvasOnScreen else { return clear() }
        var parties: [UUID: WireParty] = [:]
        for state in connection.terminals where state.project == canvas.workspace.id && canvasView.frameView(state.id) != nil {
            guard let role = service.role(of: state.id) else { continue }
            parties[state.id.value] = WireParty(terminal: state.id.value, project: state.project, role: role)
        }
        canvasView.wiring.parties = parties
        canvasView.wiring.wires = canvas.wires
        syncPanel(service, canvas)
        if let wire = left, canvasView.wiring.refusal(from: wire.source, to: wire.target) != nil { left = nil }
        let draft = subject.flatMap { $0.isDraft ? $0.wire : nil }
        canvasView.show(wires: (canvas.wires + [draft].compactMap(\.self)).map { wire in
            WireDisplay(
                wire: wire, sourceName: name(of: wire.source), targetName: name(of: wire.target),
                isActive: wire.id != draft?.id && service.state(of: wire.id)?.access == .open
            )
        })
        canvasView.show(reconnect: left != nil && canvasView.wirePanel == nil)
    }

    private func clear() {
        left = nil
        closePanel()
        canvasView.wiring.parties = [:]
        canvasView.wiring.wires = []
        canvasView.show(wires: [])
        canvasView.show(reconnect: false)
    }

    /// They went on with something else.
    func personMovedOn() {
        guard left != nil else { return }
        left = nil
        refresh()
    }

    // MARK: Panel

    private func route(of wire: CanvasWire, _ canvas: CanvasController) -> WireRoute {
        let source = state(of: wire.source), target = state(of: wire.target)
        let place = if let source, let target {
            WireText.place(project: canvas.workspace.name, of: source, and: target, home: environment().home)
        } else {
            CleanName.clean(canvas.workspace.name)
        }
        return WireRoute(
            source: name(of: wire.source), target: name(of: wire.target), place: place, goesBothWays: wire.goesBothWays
        )
    }

    private func onCanvas(_ wire: CanvasWire) -> Subject { Subject(wire: wire, isDraft: false, agents: agents(of: wire)) }

    private func show(_ page: WirePage, about replacement: Subject, follows: Bool = false) {
        guard let canvas = window?.canvasOnScreen, questions.canAsk, canvasView.canOpenAgentConnectionPanel else { return }
        subject = replacement
        isFollowing = follows
        wasOpen = service?.state(of: replacement.wire.id)?.access == .open
        if !follows { shown = nil }
        let route = route(of: replacement.wire, canvas)
        if let model = canvasView.wirePanel?.model {
            model.route = route
            model.page = page
        } else {
            let model = WirePanelModel(theme: canvasView.theme, route: route, page: page) { [weak self] in self?.act($0) }
            model.onAnnounce = { [weak self] in self?.environment().announce($0) }
            canvasView.show(sidePanel: WirePanelHostView(model: model))
        }
        environment().announce(page.spokenText)
        refresh()
    }

    /// Esc, the X, or a click out of it. What was not confirmed leaves nothing behind.
    func dismissPanel() {
        let wasReconnecting = subject?.isReconnecting == true
        closePanel()
        if wasReconnecting { notices.notifyForAMoment(.wireStillApart) }
    }

    private func closePanel() {
        subject = nil
        if canvasView.wirePanel != nil { canvasView.show(sidePanel: nil) }
    }

    private func syncPanel(_ service: any WireService, _ canvas: CanvasController) {
        guard let subject, let model = canvasView.wirePanel?.model else { return }
        let isThere = subject.isDraft
            ? canvasView.wiring.refusal(from: subject.wire.source, to: subject.wire.target) == nil
            : canvas.wires.contains { $0.id == subject.wire.id }
        // What the person was reading was about someone else.
        let isSame = subject.agents == agents(of: subject.wire)
        guard isThere, isSame || !subject.isDraft else { return closePanel() }
        if !isSame { return follow(onCanvas(subject.wire), service) }
        let route = route(of: subject.wire, canvas)
        if model.route != route { model.route = route }
        let state = service.state(of: subject.wire.id)
        switch model.page {
        case .form(let form):
            guard !form.isSending else { return }
            if !subject.isDraft, state?.access == .open { return follow(subject, service) }
            var updated = self.form(for: subject, isAgain: form.isAgain)
            updated.mayAsk = form.mayAsk
            updated.goesBothWays = form.goesBothWays && updated.canGoBothWays
            model.page = .form(updated)
        case .conversation:
            guard let state, state.access == .open else { return follow(subject, service) }
            model.page = conversation(of: subject.wire, state)
        case .status, .queue:
            if isFollowing || wasOpen && state?.access != .open { follow(subject, service) }
        }
    }

    private func form(for subject: Subject, isAgain: Bool) -> WireForm {
        let parties = canvasView.wiring.parties, wire = subject.wire
        let refusal: WireRefusal? = if let source = parties[wire.source], let target = parties[wire.target] {
            .of(source, to: target, among: [])
        } else {
            .plainShell
        }
        return WireForm(
            isAgain: isAgain, isOnCanvas: !subject.isDraft, canGoBothWays: parties[wire.source]?.role == .asksAndAnswers,
            mayAsk: !isAgain, problem: refusal?.problem(target: state(of: wire.target)?.agent)
        )
    }

    private func conversation(of wire: CanvasWire, _ state: WireState) -> WirePage {
        .conversation(WireMessage.all(
            in: state.questions, name: { name(of: $0.value) }, other: { TerminalID(wire.other(than: $0.value)) }
        ))
    }

    /// The page that what happens in the wire asks for.
    private func follow(_ subject: Subject, _ service: any WireService) {
        guard let state = service.state(of: subject.wire.id) else {
            return change(to: .form(form(for: subject, isAgain: true)), about: subject)
        }
        switch state.access {
        case .refused: return change(to: .status(.refused), about: subject)
        case .agentChanged: return change(to: .status(.agentChanged), about: subject)
        case .open: break
        }
        // The one that waits the longest is the next to go.
        let question = state.questions.last?.progress == .waiting
            ? state.questions.first { $0.progress == .waiting } : state.questions.last
        guard let question, let moment = Moment(question), !told.contains(moment) else {
            return change(to: conversation(of: subject.wire, state), about: subject)
        }
        let answerer = subject.wire.other(than: question.asker.value)
        switch question.progress {
        case .waiting: change(to: .queue(question, answerer: name(of: answerer)), about: subject, telling: moment)
        case .unanswered:
            told.insert(moment)
            alert(.wireUnanswered(answerer: name(of: answerer)), about: subject.wire, showing: answerer)
        case .notDelivered(.targetClosed):
            told.insert(moment)
            alert(.wireTargetClosed(answerer: name(of: answerer)), about: subject.wire, showing: answerer)
        default:
            guard let status = WireStatus.of(question, answeredBy: name(of: answerer)) else {
                return change(to: conversation(of: subject.wire, state), about: subject)
            }
            change(to: .status(status), about: subject, telling: moment)
        }
    }

    /// Without a word when it is the same one.
    private func change(to page: WirePage, about replacement: Subject, telling moment: Moment? = nil) {
        shown = moment
        if let model = canvasView.wirePanel?.model, subject?.wire.id == replacement.wire.id, model.page == page {
            return subject = replacement
        }
        show(page, about: replacement, follows: true)
    }

    /// `showing` is the terminal that its button goes to. The other one leads to the conversation.
    private func alert(_ content: DialogContent, about wire: CanvasWire, showing terminal: UUID) {
        questions.show(content) { [weak self] answer in
            guard let self, let answer else { return }
            if answer == 1 { _ = window?.bringToFocus(TerminalID(terminal)) } else { showConversation(of: wire.id) }
        }
    }

    // MARK: What the person does

    private func wire(_ id: UUID) -> CanvasWire? { window?.canvasOnScreen?.wires.first { $0.id == id } }

    /// They clicked it, or the notice that says that it already exists.
    func open(_ id: UUID) {
        guard let service, let wire = wire(id), !leaving.contains(id) else { return }
        follow(onCanvas(wire), service)
    }

    private func showConversation(of id: UUID) {
        guard let service, let wire = wire(id) else { return }
        guard let state = service.state(of: id), state.access == .open else { return follow(onCanvas(wire), service) }
        show(conversation(of: wire, state), about: onCanvas(wire))
    }

    /// The person pulled a wire from the first one to the second.
    private func join(_ source: UUID, _ target: UUID) {
        guard service != nil, questions.canAsk else { return }
        guard let refusal = canvasView.wiring.refusal(from: source, to: target) else { return draft(source, target) }
        if let notice = refusal.notice(source: state(of: source)?.agent, target: state(of: target)?.agent) {
            notices.notifyForAMoment(notice)
        }
    }

    private func reconnect() {
        guard let left, canvasView.wiring.refusal(from: left.source, to: left.target) == nil else { return }
        draft(left.source, left.target, isReconnecting: true)
    }

    private func draft(_ source: UUID, _ target: UUID, isReconnecting: Bool = false) {
        guard let start = canvasView.elementView(source)?.frame, let end = canvasView.elementView(target)?.frame else { return }
        if !isReconnecting { left = nil }
        let wire = CanvasWire(source: source, target: target, curve: WireCurve(from: start, to: end))
        let subject = Subject(wire: wire, isDraft: true, isReconnecting: isReconnecting, agents: agents(of: wire))
        show(.form(form(for: subject, isAgain: isReconnecting)), about: subject)
    }

    private func act(_ action: WireAction) {
        guard let model = canvasView.wirePanel?.model else { return }
        if action == .close { return dismissPanel() }
        if action == .showCanvas { return closePanel() }
        guard let subject else { return }
        switch action {
        case .toggleAsking, .toggleAnsweringBack:
            guard case .form(var form) = model.page, !form.isSending else { return }
            if action == .toggleAsking { form.mayAsk.toggle() } else if form.canGoBothWays { form.goesBothWays.toggle() }
            model.page = .form(form)
        case .connect: connect(subject, model)
        case .review: show(.form(form(for: subject, isAgain: !subject.isDraft || subject.isReconnecting)), about: subject)
        case .disconnect: askToDisconnect(subject)
        case .disconnectAnyway: disconnect(subject.wire, tells: true)
        case .cancel(let question): cancel(question, subject, model)
        case .showConversation:
            if let shown { told.insert(shown) }
            showConversation(of: subject.wire.id)
        case .open(let file):
            if let path = file.path { environment().revealFolder(path) } else { show(.status(.missing(file)), about: subject) }
        case .close, .showCanvas: break
        }
    }

    /// Nothing goes through the wire before the service has the permission, and the wire is not in the document before that.
    private func connect(_ subject: Subject, _ model: WirePanelModel) {
        let wire = subject.wire
        guard case .form(var form) = model.page, form.canConnect, let service, let canvas = window?.canvasOnScreen,
              let source = subject.agents[wire.source], let target = subject.agents[wire.target] else { return }
        form.isSending = true
        model.page = .form(form)
        let permission = WirePermission(
            wire: wire.id, source: TerminalID(wire.source), target: TerminalID(wire.target),
            sourceAgent: source, targetAgent: target,
            goesBothWays: form.goesBothWays && form.canGoBothWays
        )
        Task { [weak self, form] in
            let answer = await service.allow(permission)
            guard let self else { return }
            // They left the panel, or went to another project.
            let isWanted = self.subject?.wire.id == wire.id && canvasView.wirePanel?.model === model
                && window?.canvasOnScreen === canvas
            guard isWanted else {
                if answer == .allowed { _ = await service.disconnect(wire.id) }
                return
            }
            switch answer {
            case .allowed:
                let isPlaced = subject.isDraft
                    ? canvas.connect(wire, goesBothWays: permission.goesBothWays)
                    : canvas.setGoesBothWays(permission.goesBothWays, on: wire.id)
                left = nil
                closePanel()
                refresh()
                guard isPlaced else {
                    _ = await service.disconnect(wire.id)
                    return
                }
                environment().announce("\(source.displayName) e \(target.displayName) conectados.")
            case .refused: show(.status(.refused), about: subject)
            case .failed:
                var again = form
                again.isSending = false
                model.page = .form(again)
                notices.notifyForAMoment(.wireNotMade)
            }
        }
    }

    private func askToDisconnect(_ subject: Subject) {
        guard let service, let canvas = window?.canvasOnScreen, !subject.isDraft else { return }
        let wire = subject.wire
        // Nothing goes through it, and there is nothing to lose.
        guard let state = service.state(of: wire.id), state.access == .open else { return disconnect(wire, tells: false) }
        if let waiting = state.questions.first(where: { $0.progress == .waiting }) {
            return show(.status(.disconnectingBusy(waiting)), about: subject)
        }
        questions.show(.disconnecting(route(of: wire, canvas))) { [weak self] answer in
            guard let self, let answer else { return }
            if answer == 1 { disconnect(wire, tells: false) } else { showConversation(of: wire.id) }
        }
    }

    /// With `tells`, the panel says how it ended.
    private func disconnect(_ wire: CanvasWire, tells: Bool) {
        guard let service, let canvas = window?.canvasOnScreen, leaving.insert(wire.id).inserted else { return }
        Task { [weak self] in
            let isDone = await service.disconnect(wire.id)
            guard let self else { return }
            leaving.remove(wire.id)
            guard isDone else { return notices.notifyForAMoment(.wireNotRemoved) }
            let isInPanel = subject?.wire.id == wire.id
            if isInPanel { subject = nil }
            canvas.disconnect(wire.id)
            guard window?.canvasOnScreen === canvas else { return }
            left = wire
            if isInPanel {
                if tells, let model = canvasView.wirePanel?.model {
                    model.page = .status(.disconnected)
                    environment().announce(model.page.spokenText)
                } else {
                    closePanel()
                }
            }
            if !tells { environment().announce("Terminais desconectados.") }
            refresh()
        }
    }

    private func cancel(_ question: UUID, _ subject: Subject, _ model: WirePanelModel) {
        guard let service, let asked = service.state(of: subject.wire.id)?.questions.first(where: { $0.id == question })
        else { return }
        let wasInQueue = if case .queue = model.page { true } else { false }
        Task { [weak self] in
            let result = await service.cancel(question, of: subject.wire.id)
            // For another panel, or none, the conversation says it later.
            guard let self, self.subject?.wire.id == subject.wire.id else { return }
            switch result {
            case .cancelled:
                refresh()
                guard wasInQueue else { return environment().announce("Pedido cancelado.") }
                let answerer = name(of: subject.wire.other(than: asked.asker.value))
                alert(.wireCancelled(answerer: answerer), about: subject.wire, showing: asked.asker.value)
            case .tooLate: show(.status(.cancelledTooLate(asked)), about: subject)
            case .failed: notices.notifyForAMoment(.wireNotCancelled)
            }
        }
    }

    /// The person clicked the action of this one.
    func act(on notice: CanvasNotice) {
        notices.dismiss(notice)
        switch notice {
        case .wireExists(let wire, _, _): open(wire)
        case .wireNotLinked: window?.explainCodexConnection()
        default: break
        }
    }
}

extension WireFlow.Moment {
    /// `nil` for what only the conversation tells.
    init?(_ question: WireQuestion) {
        let kind: String? = switch question.progress {
        case .waiting: "waiting"
        case .delivered: "delivered"
        case .answering: "answering"
        case .answered(let reply): reply.isLate ? "late" : nil
        case .unanswered: "unanswered"
        case .unconfirmed: "unconfirmed"
        case .notDelivered(.targetClosed): "targetClosed"
        case .notDelivered(.sourceClosed): "sourceClosed"
        case .notDelivered: nil
        }
        guard let kind else { return nil }
        self.init(question: question.id, kind: kind)
    }
}
