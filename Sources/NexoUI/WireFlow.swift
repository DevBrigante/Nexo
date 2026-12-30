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
    /// From `start` on.
    private var service: (any WireService)?

    /// The wire that the panel is about.
    private struct Subject {
        let wire: CanvasWire
        /// The person has not confirmed it, and it is not in the document.
        let isDraft: Bool
        /// It takes the place of one that they disconnected.
        var isReconnecting = false
        /// Who was in its terminals when the panel came. The person decides about these.
        var agents: [UUID: Agent]
    }

    private var subject: Subject?
    /// The person wanted to cancel these, and they had already gone.
    private var goneAnyway: Set<UUID> = []
    /// The notice of each wire that is in pause, also after it left the canvas.
    private var pauses: [UUID: CanvasNotice] = [:]
    /// Of those, the ones that the panel of a wire, or what the person was asked about one, keeps off the canvas.
    private var hushed: Set<UUID> = []
    /// The person was asked whether to disconnect a wire.
    private var isAsking = false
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
        service = environment().wires?(connection)
        service?.onChange = { [weak self] in self?.refresh() }
        refresh()
    }

    // MARK: What is there

    /// While the service is away, what the frame still shows.
    private func state(of terminal: UUID) -> TerminalState? {
        connection.terminals.first { $0.id.value == terminal } ?? canvasView.frameView(TerminalID(terminal))?.state
    }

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
            parties[state.id.value] = WireParty(terminal: state.id.value, project: state.project, role: service.role(of: state))
        }
        canvasView.wiring.parties = parties
        canvasView.wiring.wires = canvas.wires
        syncPanel(service, canvas)
        if let wire = left, canvasView.wiring.refusal(from: wire.source, to: wire.target) != nil { left = nil }
        let draft = subject.flatMap { $0.isDraft ? $0.wire : nil }
        canvasView.show(wires: (canvas.wires + [draft].compactMap(\.self)).map { wire in
            let route = route(of: wire, canvas)
            return WireDisplay(
                wire: wire, sourceName: route.source, targetName: route.targetName.named,
                look: wire.id == draft?.id ? .draft : look(of: service.state(of: wire.id))
            )
        })
        canvasView.show(reconnect: left != nil && canvasView.wirePanel == nil)
        tellPauses(service, canvas)
    }

    private func look(of state: WireState?) -> WireDisplay.Look {
        switch state?.access {
        case .open: .active
        case .paused: .paused
        case .over, nil: .idle
        }
    }

    /// Until the pause is over, or another notice takes its place. With the panel of a wire open none shows, because in a short
    /// window it takes the room of the panel: what is still in pause comes back when the panel leaves.
    private func tellPauses(_ service: any WireService, _ canvas: CanvasController) {
        let paused = canvas.wires.filter { service.state(of: $0.id)?.access == .paused }
        for (id, notice) in pauses where !paused.contains(where: { $0.id == id }) {
            pauses[id] = nil
            hushed.remove(id)
            if notices.has(notice) { notices.dismiss(notice) }
        }
        let isQuiet = canvasView.wirePanel != nil || isAsking
        for wire in paused {
            let known = pauses[wire.id], notice = known ?? .wirePaused(wire.id, route(of: wire, canvas))
            pauses[wire.id] = notice
            if isQuiet || leaving.contains(wire.id) {
                hushed.insert(wire.id)
                if notices.has(notice) { notices.dismiss(notice) }
            } else if hushed.remove(wire.id) != nil || known == nil {
                notices.notify(notice)
            }
        }
    }

    /// What came of what the person did. If this wire is in pause, it still is, and its notice comes after this one. If not,
    /// the pause that was on the canvas does.
    private func tell(_ notice: CanvasNotice, about wire: UUID) {
        let pause = pauses[wire] ?? pauses.values.first { notices.has($0) }
        notices.notifyForAMoment(notice)
        guard let pause, canvasView.wirePanel == nil else { return }
        hushed.remove(wire)
        notices.put(pause, under: notice)
    }

    private func clear() {
        left = nil
        goneAnyway = []
        // They are told again when the project comes back.
        for notice in pauses.values where notices.has(notice) { notices.dismiss(notice) }
        pauses = [:]
        hushed = []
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

    /// Between those that the person connected, or the ones that are there now.
    private func route(of wire: CanvasWire, _ canvas: CanvasController) -> WireRoute {
        let ends = service?.state(of: wire.id)?.ends ?? [], home = environment().home
        func name(_ terminal: UUID) -> String {
            ends.first { $0.terminal.value == terminal }?.agent.displayName ?? self.name(of: terminal)
        }
        return WireRoute(
            source: name(wire.source), target: name(wire.target), project: CleanName.clean(canvas.workspace.name),
            sourcePlace: state(of: wire.source).map { WireText.place(of: $0, home: home) },
            targetPlace: state(of: wire.target).map { WireText.place(of: $0, home: home) },
            goesBothWays: wire.goesBothWays
        )
    }

    /// For the form, which is about the ones that are there now.
    private func currentRoute(of wire: CanvasWire, _ canvas: CanvasController) -> WireRoute {
        var route = route(of: wire, canvas)
        (route.source, route.target, route.goesBothWays) = (name(of: wire.source), name(of: wire.target), false)
        return route
    }

    private func onCanvas(_ wire: CanvasWire) -> Subject { Subject(wire: wire, isDraft: false, agents: agents(of: wire)) }

    /// VoiceOver hears of another page, and not of each message.
    private func show(_ page: WirePage, about replacement: Subject) {
        guard let canvas = window?.canvasOnScreen, questions.canAsk, canvasView.canOpenAgentConnectionPanel else { return }
        let before = subject?.wire.id == replacement.wire.id ? canvasView.wirePanel?.model.page : nil
        subject = replacement
        let route = if case .form = page { currentRoute(of: replacement.wire, canvas) } else { route(of: replacement.wire, canvas) }
        if let model = canvasView.wirePanel?.model {
            if model.route != route { model.route = route }
            model.page = page
        } else {
            let model = WirePanelModel(theme: canvasView.theme, route: route, page: page) { [weak self] in self?.act($0) }
            model.onAnnounce = { [weak self] in self?.environment().announce($0) }
            // What was said of a wire before this one has nothing to add, and in a short window it takes the room of the panel.
            notices.dismiss { $0.isAboutWire && !$0.givesWay }
            canvasView.show(sidePanel: WirePanelHostView(model: model))
        }
        guard before != page else { return }
        if before?.spokenText != page.spokenText { environment().announce(page.spokenText) }
        refresh()
    }

    /// Esc, the X, or a click out of it. What was not confirmed leaves nothing behind.
    func dismissPanel() {
        let apart = subject.flatMap { $0.isReconnecting ? $0.wire.id : nil }
        closePanel()
        if let apart { tell(.wireStillApart, about: apart) }
    }

    private func closePanel() {
        subject = nil
        if canvasView.wirePanel != nil { canvasView.show(sidePanel: nil) }
    }

    private func syncPanel(_ service: any WireService, _ canvas: CanvasController) {
        guard var subject, let model = canvasView.wirePanel?.model, !leaving.contains(subject.wire.id) else { return }
        let isThere = subject.isDraft
            ? canvasView.wiring.refusal(from: subject.wire.source, to: subject.wire.target) == nil
            : canvas.wires.contains { $0.id == subject.wire.id }
        let agents = agents(of: subject.wire), isSame = subject.agents == agents
        // What the person was about to allow was for the other one.
        guard isThere, isSame || !subject.isDraft else { return closePanel() }
        // `connect` waits for the service, and goes on from here.
        if case .form(let form) = model.page, form.isSending { return }
        guard case .form(let form) = model.page, service.state(of: subject.wire.id)?.isAllowed != true else {
            return show(page(of: subject.wire), about: onCanvas(subject.wire))
        }
        let route = currentRoute(of: subject.wire, canvas)
        if model.route != route { model.route = route }
        var updated = self.form(for: subject)
        updated.reason = form.reason
        if isSame {
            updated.goesBothWays = form.goesBothWays && updated.canGoBothWays
            updated.error = form.error
        } else {
            // To open the agents that were missing is not to change them.
            if subject.agents.count == 2 { updated.reason = WireText.agentChanged }
            subject.agents = agents
            self.subject = subject
        }
        guard model.page != .form(updated) else { return }
        model.page = .form(updated)
        if !isSame { environment().announce(model.page.spokenText) }
    }

    /// Nothing comes checked, whatever was allowed before.
    private func form(for subject: Subject) -> WireForm {
        let parties = canvasView.wiring.parties, wire = subject.wire
        let state = service?.state(of: wire.id)
        let isOver = state.map { !$0.isAllowed } ?? false
        return WireForm(
            reason: subject.isDraft ? nil : isOver ? WireText.agentChanged : WireText.reopened, isOnCanvas: !subject.isDraft,
            canGoBothWays: parties[wire.source]?.role == .asksAndAnswers,
            obstacle: refusal(of: wire)?.obstacle(target: self.state(of: wire.target)?.agent)
        )
    }

    /// Why the two of a wire that is on the canvas could not be connected now.
    private func refusal(of wire: CanvasWire) -> WireRefusal? {
        let parties = canvasView.wiring.parties
        guard let source = parties[wire.source], let target = parties[wire.target] else { return .plainShell }
        return .of(source, to: target, among: [])
    }

    /// What the click on a wire opens: what went through it, or how to connect it.
    private func page(of wire: CanvasWire) -> WirePage {
        guard let canvas = window?.canvasOnScreen, let state = service?.state(of: wire.id),
              state.isAllowed || !state.questions.isEmpty else { return .form(form(for: onCanvas(wire))) }
        let access: WireConversation.Access = switch state.access {
        case .open: .open
        case .paused: .paused
        case .over: .over(canConnect: refusal(of: wire) == nil)
        }
        let messages = WireMessage.all(in: state, route: route(of: wire, canvas), goneAnyway: goneAnyway)
        return .conversation(WireConversation(messages: messages, access: access))
    }

    // MARK: What the person does

    private func wire(_ id: UUID) -> CanvasWire? { window?.canvasOnScreen?.wires.first { $0.id == id } }

    /// They clicked it, or the notice that says that it already exists.
    func open(_ id: UUID) {
        guard service != nil, let wire = wire(id), !leaving.contains(id) else { return }
        show(page(of: wire), about: onCanvas(wire))
    }

    /// The person pulled a wire from the first one to the second.
    private func join(_ source: UUID, _ target: UUID) {
        guard let service, questions.canAsk else { return }
        guard let refusal = canvasView.wiring.refusal(from: source, to: target) else { return draft(source, target) }
        // Nothing goes through that one, and its panel says why.
        if case .alreadyConnected(let wire) = refusal, service.state(of: wire)?.isAllowed != true { return open(wire) }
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
        show(.form(form(for: subject)), about: subject)
    }

    private func act(_ action: WireAction) {
        guard let model = canvasView.wirePanel?.model, let subject else { return }
        switch action {
        case .toggleAnsweringBack:
            guard case .form(var form) = model.page, !form.isSending, form.canGoBothWays else { return }
            form.goesBothWays.toggle()
            model.page = .form(form)
        case .connect: connect(subject, model)
        case .connectAgain:
            let now = onCanvas(subject.wire)
            show(.form(form(for: now)), about: now)
        case .disconnect: askToDisconnect(subject)
        case .cancel(let question): cancel(question, subject)
        case .goOn: goOn(subject.wire.id)
        case .close: dismissPanel()
        }
    }

    /// Nothing goes through the wire before the service has the permission, and the wire is not in the document before that.
    private func connect(_ subject: Subject, _ model: WirePanelModel) {
        let wire = subject.wire
        guard case .form(var form) = model.page, form.canConnect, let service, let canvas = window?.canvasOnScreen,
              let source = subject.agents[wire.source], let target = subject.agents[wire.target] else { return }
        form.isSending = true
        form.error = nil
        model.page = .form(form)
        let allowed = Wire(
            id: wire.id, first: WireEnd(terminal: TerminalID(wire.source), agent: source),
            second: WireEnd(terminal: TerminalID(wire.target), agent: target),
            firstAsks: true, secondAsks: form.goesBothWays && form.canGoBothWays
        )
        Task { [weak self, form] in
            let answer = await service.allow(allowed)
            guard let self else { return }
            // They left the panel, or went to another project.
            let isWanted = self.subject?.wire.id == wire.id && canvasView.wirePanel?.model === model
                && window?.canvasOnScreen === canvas
            guard isWanted else {
                if answer == .allowed { _ = await service.disconnect(wire.id) }
                return
            }
            var again = form
            again.isSending = false
            switch answer {
            case .allowed:
                let isPlaced = subject.isDraft
                    ? canvas.connect(wire, goesBothWays: allowed.secondAsks)
                    : canvas.setGoesBothWays(allowed.secondAsks, on: wire.id)
                left = nil
                closePanel()
                refresh()
                guard isPlaced else {
                    _ = await service.disconnect(wire.id)
                    return
                }
                if let placed = self.wire(wire.id) { tell(.wireReady(route(of: placed, canvas)), about: wire.id) }
                return
            case .agentChanged: again.reason = WireText.agentChanged
            case .refused(let terminal):
                let route = currentRoute(of: wire, canvas)
                again.error = WireText.refused(by: terminal?.value == wire.source ? route.sourceName : route.targetName)
            case .tooMany: again.error = WireText.tooMany
            case .failed: notices.notifyForAMoment(.wireNotMade)
            }
            model.page = .form(again)
            if let error = again.error ?? (answer == .agentChanged ? again.reason : nil) { environment().announceError(error) }
            // What changed in the terminals while it waited.
            refresh()
        }
    }

    /// Without a question when there is nothing to lose.
    private func askToDisconnect(_ subject: Subject) {
        guard let service, let canvas = window?.canvasOnScreen, !subject.isDraft else { return }
        let wire = subject.wire
        guard let state = service.state(of: wire.id), !state.questions.isEmpty else { return disconnect(wire) }
        isAsking = true
        questions.show(.disconnecting(route(of: wire, canvas), state)) { [weak self] answer in
            guard let self else { return }
            isAsking = false
            if answer == 1 { disconnect(wire) } else if answer != nil { open(wire.id) }
            refresh()
        }
    }

    private func disconnect(_ wire: CanvasWire) {
        guard let service, let canvas = window?.canvasOnScreen, leaving.insert(wire.id).inserted else { return }
        Task { [weak self] in
            let isDone = await service.disconnect(wire.id)
            guard let self else { return }
            leaving.remove(wire.id)
            guard isDone else { return tell(.wireNotRemoved, about: wire.id) }
            if subject?.wire.id == wire.id { closePanel() }
            canvas.disconnect(wire.id)
            guard window?.canvasOnScreen === canvas else { return }
            left = wire
            environment().announce("Terminais desconectados.")
            refresh()
        }
    }

    private func cancel(_ question: UUID, _ subject: Subject) {
        guard let service else { return }
        Task { [weak self] in
            let result = await service.cancel(question)
            guard let self else { return }
            switch result {
            case .cancelled: environment().announce("Pergunta cancelada.")
            case .tooLate:
                goneAnyway.insert(question)
                refresh()
                environment().announce("A pergunta foi entregue antes do cancelamento.")
            case .failed: notices.notifyForAMoment(.wireNotCancelled)
            }
        }
    }

    private func goOn(_ wire: UUID) {
        guard let service else { return }
        Task { [weak self] in
            if await !service.goOn(wire) { self?.tell(.wireNotResumed, about: wire) }
        }
    }

    /// The person clicked the action of this one.
    func act(on notice: CanvasNotice) {
        notices.dismiss(notice)
        switch notice {
        case .wireExists(let wire, _, _): open(wire)
        case .wirePaused(let wire, _): goOn(wire)
        case .wireNotLinked: window?.explainCodexConnection()
        default: break
        }
    }
}
