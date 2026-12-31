import Foundation
import NexoCanvas
import NexoProtocol

/// The groups of the project on the screen: what the canvas shows of each one, what the person decides, and what they see of what
/// was said. Where they are is up to the document, and what may pass is up to `GroupService`. Without one, nothing of this is on the
/// canvas.
///
/// The service says who is in a group that is active. One that only the document has carries nothing, and waits for the person.
@MainActor
final class GroupFlow {
    weak var window: (any WireWindow)?
    private let canvasView: CanvasView
    private let connection: ServiceConnection
    private let questions: QuestionBoard
    private let notices: NoticeBoard
    private let pauses: PauseNotices
    private let environment: () -> WindowEnvironment
    /// From `start` on.
    private var service: (any GroupService)?

    /// What the panel is about.
    private enum Subject: Equatable {
        /// The terminals to put together, with the agents that the person sees in them.
        case draft([UUID], agents: [UUID: Agent])
        case joining(UUID, group: UUID, Agent)
        case members(UUID)
        case conversation(UUID)
        case outside(UUID, group: UUID)
        case ended(UUID)
    }

    private var subject: Subject?
    /// Of the last time the panel came, changed what it is about, or left.
    private var showing = 0
    /// The person wanted to cancel these, and they had already gone.
    private var goneAnyway: Set<UUID> = []
    /// Those that wait for the service, to come or to leave.
    private var forming: Set<UUID> = [], leaving: Set<UUID> = []
    /// The service did not answer when the person allowed these again. If it did it late, it undoes it, and they still wait for
    /// the person on the canvas.
    private var unanswered: Set<UUID> = []
    /// Nothing is left of these, and the canvas may still have them. True when something had been said there.
    private var undone: [UUID: Bool] = [:]
    /// The notice of each conversation that is still kept, until the person opens it. After that it is only in the menu.
    private var endings: [UUID: CanvasNotice] = [:]
    private var seen: Set<UUID> = []

    init(
        canvasView: CanvasView, connection: ServiceConnection, questions: QuestionBoard, notices: NoticeBoard,
        pauses: PauseNotices, environment: @escaping () -> WindowEnvironment
    ) {
        self.canvasView = canvasView
        self.connection = connection
        self.questions = questions
        self.notices = notices
        self.pauses = pauses
        self.environment = environment
        canvasView.wiring.onDropOnGroup = { [weak self] in self?.pull($0, to: $1) }
        canvasView.onGroupClick = { [weak self] in self?.open($0) }
        canvasView.onGroupLineClick = { [weak self] in self?.openOutside($0, of: $1) }
    }

    func start() {
        service = environment().groups?(connection)
        service?.onChange = { [weak self] in self?.refresh() }
        service?.onEnd = { [weak self] in self?.ended($0) }
        connection.onGroupUndone = { [weak self] in
            self?.undone[$0] = $1
            self?.refresh()
        }
        canvasView.arrange.offersGroups = service != nil
        refresh()
    }

    /// Another one took the place of the panel, or something took it away.
    func panelGone(_ panel: SidePanelHostView) {
        if panel is GroupPanelHostView {
            subject = nil
            showing += 1
        }
        refresh()
    }

    // MARK: What is there

    private var ledger: GroupLedger { service?.ledger ?? GroupLedger() }

    private func group(_ id: UUID) -> CanvasGroup? { window?.canvasOnScreen?.groups.first { $0.id == id } }

    private func live(_ id: UUID) -> LiveGroup? { ledger.active[id]?.live }

    /// While the service is away, what the frame still shows.
    private func state(of terminal: UUID) -> TerminalState? {
        connection.terminals.first { $0.id.value == terminal } ?? canvasView.frameView(TerminalID(terminal))?.state
    }

    /// The terminals, the groups or what was said in them changed, or another project came.
    func refresh() {
        guard service != nil else { return }
        guard let canvas = window?.canvasOnScreen else { return clear() }
        syncUndone(canvas)
        syncDocument(canvas)
        syncPanel(canvas)
        canvasView.show(groups: canvas.groups.map(display), joining: joining)
        syncLeft()
        tellPauses(canvas)
        tellEndings(canvas)
    }

    private func clear() {
        goneAnyway = []
        pauses.clear(.group)
        // They are told again when the project comes back.
        for notice in endings.values where notices.has(notice) { notices.dismiss(notice) }
        endings = [:]
        closePanel()
        canvasView.show(groups: [], joining: nil)
    }

    /// The person had taken one out, and only another was left. They saw a group that went on, so they hear of this.
    private func syncUndone(_ canvas: CanvasController) {
        for group in canvas.groups {
            guard let withTalk = undone.removeValue(forKey: group.id) else { continue }
            canvas.removeGroup(group.id)
            notices.notifyInTurn(.groupGone(group.name, withTalk: withTalk), asked: nil)
        }
    }

    /// The document has what the service says, and what it says nothing of.
    private func syncDocument(_ canvas: CanvasController) {
        for group in canvas.groups where ledger.ended[group.id] != nil { canvas.removeGroup(group.id) }
        let here = ledger.active.values.map(\.live)
            .filter { $0.project == canvas.workspace.id && !forming.contains($0.id) && !leaving.contains($0.id) }
        for live in here.sorted(by: { $0.id.uuidString < $1.id.uuidString }) { place(live, canvas) }
    }

    /// False when it has no place there.
    @discardableResult
    private func place(_ live: LiveGroup, _ canvas: CanvasController) -> Bool {
        let members = live.members.filter { canvasView.frameView($0.terminal) != nil }
            .map { CanvasGroup.Member(terminal: $0.terminal.value, isOutside: $0.isOutside) }
        return canvas.setGroup(live.id, name: live.name, members: members)
    }

    private func display(_ group: CanvasGroup) -> GroupDisplay {
        let live = live(group.id)
        return GroupDisplay(
            id: group.id, name: CleanName.withoutControls(group.name),
            look: live.map { $0.isPaused ? .paused : .active } ?? .inactive, frame: group.frame,
            lines: group.members.map { member in
                GroupDisplay.Line(
                    terminal: member.terminal, name: name(of: member.terminal), isOutside: member.isOutside,
                    takesPart: live?.members.first { $0.terminal.value == member.terminal }?.mayAsk == true
                )
            }
        )
    }

    /// The line that the person pulled, and has not confirmed.
    private var joining: (terminal: UUID, group: UUID)? {
        guard case .joining(let terminal, let group, _) = subject else { return nil }
        return (terminal, group)
    }

    private func name(of terminal: UUID) -> String {
        guard let state = state(of: terminal) else { return "Terminal" }
        return state.agent?.displayName ?? CleanName.clean(state.shell)
    }

    // MARK: Notices

    private func tellPauses(_ canvas: CanvasController) {
        pauses.update(
            .group, canvas.groups.filter { live($0.id)?.isPaused == true }.map { ($0.id, .groupPaused($0.id, $0.name)) },
            leaving: leaving
        )
    }

    private func conversations(_ canvas: CanvasController) -> [EndedGroup] {
        ledger.ended.values.map(\.group).filter { $0.project == canvas.workspace.id }
            .sorted { ($0.endedAt, $0.id.uuidString) < ($1.endedAt, $1.id.uuidString) }
    }

    private func tellEndings(_ canvas: CanvasController) {
        let kept = conversations(canvas)
        for (id, notice) in endings where !kept.contains(where: { $0.id == id }) {
            endings[id] = nil
            if notices.has(notice) { notices.dismiss(notice) }
        }
        for group in kept where endings[group.id] == nil && !seen.contains(group.id) {
            let notice = CanvasNotice.groupEnded(group.id, group.name)
            endings[group.id] = notice
            notices.notify(notice)
        }
    }

    private func ended(_ group: EndedGroup) {
        guard let canvas = window?.canvasOnScreen, group.project == canvas.workspace.id, !leaving.contains(group.id) else { return }
        if group.reason == .dissolved, unanswered.remove(group.id) != nil { return refresh() }
        // Without the conversation, the ledger has nothing of it.
        canvas.removeGroup(group.id)
        refresh()
        if group.reason == .terminalClosed, !group.hasConversation {
            notices.notifyInTurn(.groupGone(group.name, withTalk: false), asked: nil)
        }
    }

    /// A terminal closed, and the canvas does not have this group anymore. Of one that is active, the service tells.
    func gone(_ group: CanvasGroup) {
        guard service != nil, live(group.id) == nil, ledger.ended[group.id] == nil, !leaving.contains(group.id) else { return }
        notices.notifyInTurn(.groupGone(group.name, withTalk: undone.removeValue(forKey: group.id) == true), asked: nil)
    }

    /// Another agent came to the terminal that the person took out, or the same one was closed: to undo gives it nothing.
    private func syncLeft() {
        for notice in notices.passing {
            guard case .groupLeft(var member, let group, let name, let who, let canUndo) = notice,
                  let agent = member.agent, state(of: member.terminal.value)?.agent != agent else { continue }
            member.agent = nil
            notices.update(notice, to: .groupLeft(member, group, name, who: who, canUndo: canUndo))
        }
    }

    /// The person clicked the action of this one.
    func act(on notice: CanvasNotice) {
        notices.dismiss(notice)
        switch notice {
        case .groupPaused(let group, _): goOn(group)
        case .groupEnded(let group, _): openEnded(group)
        case .groupReady(let group, _, _, _):
            // With nothing said there is nothing to lose.
            if ledger.active[group]?.questions.isEmpty == false { askToDissolve(group) } else { dissolve(group) }
        case .groupLeft(let member, let group, _, _, _): bringBack(member, to: group, asked: notices.offers)
        default: break
        }
    }

    // MARK: Rows

    private func rows(of group: CanvasGroup) -> [GroupRow] {
        let live = live(group.id)
        return rows(group.members.map { member in
            (member, live.map { $0.members.first { $0.terminal.value == member.terminal }?.isAllowed ?? false })
        })
    }

    private func rows(_ members: [(member: CanvasGroup.Member, isAllowed: Bool?)]) -> [GroupRow] {
        GroupRow.all(members.compactMap { member, isAllowed in
            state(of: member.terminal).map { state in
                GroupRow.Source(
                    terminal: member.terminal, agent: state.agent, role: state.wireRole, shell: state.shell,
                    folder: state.folder, branch: state.branch, isOutside: member.isOutside, isAllowed: isAllowed
                )
            }
        }, home: environment().home)
    }

    private func role(of terminal: UUID) -> WireRole { state(of: terminal)?.wireRole ?? .noAgent }

    // MARK: Pages

    private func page(_ subject: Subject, _ canvas: CanvasController) -> GroupPage? {
        switch subject {
        case .draft(let terminals, _): return draft(of: terminals, canvas).map(GroupPage.new)
        case .joining(let terminal, let group, _): return join(terminal, to: group, canvas).map(GroupPage.join)
        case .members(let id): return group(id).map { .members(members(of: $0)) }
        case .conversation(let id):
            guard let group = group(id), let active = ledger.active[id] else { return nil }
            return .conversation(GroupConversation(
                group: group.name, kind: .active(isPaused: active.live.isPaused),
                messages: GroupMessage.all(active.questions, group: group.name, goneAnyway: goneAnyway)
            ))
        case .outside(let terminal, let id):
            guard let group = group(id), group.outside.contains(terminal) else { return nil }
            guard let active = ledger.active[id] else {
                return .conversation(GroupConversation(
                    group: group.name, kind: .cutOff(name: name(of: terminal), canConfirm: canConfirm(group)), messages: []
                ))
            }
            return .conversation(GroupConversation(
                group: group.name, kind: .outside(name: name(of: terminal)),
                messages: GroupMessage.all(active.questions, group: group.name, outside: terminal, goneAnyway: goneAnyway)
            ))
        case .ended(let id):
            guard let ended = ledger.ended[id], ended.group.project == canvas.workspace.id else { return nil }
            return .conversation(GroupConversation(
                group: ended.group.name, kind: .ended(at: WireText.time(ended.group.endedAt)),
                messages: GroupMessage.all(ended.questions, group: ended.group.name, isOver: true)
            ))
        }
    }

    private func draft(of terminals: [UUID], _ canvas: CanvasController) -> GroupDraft? {
        let there = terminals.filter { canvasView.frameView(TerminalID($0)) != nil }
        guard there.count > 1 else { return nil }
        let rows = rows(there.map { (CanvasGroup.Member(terminal: $0, isOutside: role(of: $0) == .onlyAsks), nil) })
        let suggested = canvas.suggestedGroupName
        var draft = GroupDraft(
            name: suggested, suggestedName: suggested, inside: rows.filter { !$0.isOutside }, outside: rows.filter(\.isOutside)
        )
        for i in draft.outside.indices { draft.outside[i].note = GroupText.outside }
        draft.obstacle = obstacle(to: draft, canvas)
        return draft
    }

    private func obstacle(to draft: GroupDraft, _ canvas: CanvasController) -> String? {
        for row in draft.inside {
            guard let other = canvas.groups.first(where: { $0.inside.contains(row.id) }) else { continue }
            return GroupText.isInOther(GroupText.who(row, among: draft.inside + draft.outside), other.name)
        }
        guard draft.inside.count(where: { role(of: $0.id) == .asksAndAnswers }) > 1 else {
            return ([GroupText.tooFew] + draft.outside.prefix(1).map { "O \($0.name) não recebe." }).joined(separator: " ")
        }
        if max(draft.inside.count, draft.outside.count) > CanvasGroup.maxMembers { return GroupText.tooManyMembers }
        return canvas.groups.count < CanvasGroup.maxGroups ? nil : GroupText.tooManyGroups
    }

    private func join(_ terminal: UUID, to id: UUID, _ canvas: CanvasController) -> GroupJoin? {
        guard let group = group(id), live(id) != nil, !group.inside.contains(terminal),
              var row = rows([(CanvasGroup.Member(terminal: terminal), nil)]).first else { return nil }
        row.note = nil
        var join = GroupJoin(group: group.name, row: row, way: .either)
        switch role(of: terminal) {
        case .noAgent, .notLinked: return nil
        case .onlyAsks: join.way = .onlyAsks
        case .asksAndAnswers:
            if let other = canvas.groups.first(where: { $0.inside.contains(terminal) }) {
                join.obstacle = GroupText.isInOther(row.name, other.name, toJoin: true)
            } else if group.inside.count >= CanvasGroup.maxMembers {
                join.obstacle = GroupText.tooManyMembers
            }
        }
        return join
    }

    private func members(of group: CanvasGroup) -> GroupMembers {
        let rows = rows(of: group), live = live(group.id)
        return GroupMembers(
            group: group.name, access: live.map { $0.isPaused ? .paused : .active } ?? .inactive(canConfirm: canConfirm(group)),
            inside: rows.filter { !$0.isOutside }, outside: rows.filter(\.isOutside)
        )
    }

    private func canConfirm(_ group: CanvasGroup) -> Bool { group.inside.count { role(of: $0) == .asksAndAnswers } > 1 }

    // MARK: Panel

    /// VoiceOver hears of another page, and not of each message.
    private func show(_ replacement: Subject) {
        guard let canvas = window?.canvasOnScreen, questions.canAsk, canvasView.canOpenAgentConnectionPanel,
              let page = page(replacement, canvas) else { return }
        subject = replacement
        showing += 1
        if let model = canvasView.groupPanel?.model {
            model.page = page
        } else {
            let model = GroupPanelModel(theme: canvasView.theme, page: page) { [weak self] in self?.act($0) }
            model.onAnnounce = { [weak self] in self?.environment().announce($0) }
            // In a short window it takes the room of the panel.
            notices.dismissPassing()
            let panel = GroupPanelHostView(model: model)
            panel.clipboard = environment().clipboard
            canvasView.show(sidePanel: panel)
        }
        environment().announce(page.spokenText)
        refresh()
    }

    /// Esc, the X, or a click out of it. What was not confirmed leaves nothing behind.
    func dismissPanel() { closePanel() }

    private func closePanel() {
        subject = nil
        if canvasView.groupPanel != nil { canvasView.show(sidePanel: nil) }
    }

    /// What the person sees is always how things are. What they typed, and how their last try ended, stay.
    private func syncPanel(_ canvas: CanvasController) {
        guard let model = canvasView.groupPanel?.model, var subject, !model.isSending else { return }
        // It ended while they were reading, and there is more to read.
        if case .conversation(let id) = subject, ledger.ended[id] != nil {
            subject = .ended(id)
            see(id)
        }
        guard var page = page(subject, canvas) else { return closePanel() }
        switch (model.page, page) {
        case (.new(let before), .new(var draft)):
            draft.name = before.name == before.suggestedName ? draft.suggestedName : before.name
            draft.error = before.error
            if case .draft(let terminals, let agents) = subject {
                let now = self.agents(of: terminals)
                if now != agents {
                    draft.error = draft.obstacle == nil ? GroupText.agentChanged : nil
                    subject = .draft(terminals, agents: now)
                }
            }
            page = .new(draft)
        case (.join(let before), .join(var join)):
            join.error = before.error
            if case .joining(let terminal, let group, let agent) = subject, let now = state(of: terminal)?.connectedAgent, now != agent {
                join.error = GroupText.agentChanged
                subject = .joining(terminal, group: group, now)
            }
            page = .join(join)
        case (.members(let before), .members(var members)):
            // The same rows, with the same agents.
            if before.inside == members.inside, before.outside == members.outside { members.error = before.error }
            page = .members(members)
        default: break
        }
        self.subject = subject
        guard model.page != page else { return }
        let before = model.page.spokenText
        model.page = page
        if before != page.spokenText { environment().announce(page.spokenText) }
    }

    private func agents(of terminals: [UUID]) -> [UUID: Agent] {
        var agents: [UUID: Agent] = [:]
        for terminal in terminals { agents[terminal] = state(of: terminal)?.connectedAgent }
        return agents
    }

    // MARK: What the person opens

    /// To put these together, from the bar of the selection or from the menu.
    func propose(_ terminals: [UUID]) {
        guard service != nil, terminals.count > 1 else { return }
        show(.draft(terminals, agents: agents(of: terminals)))
    }

    /// They pressed its node.
    func open(_ id: UUID) {
        guard service != nil, !leaving.contains(id) else { return }
        show(.members(id))
    }

    /// They pressed the line of one that is connected from outside.
    private func openOutside(_ terminal: UUID, of id: UUID) {
        guard service != nil, !leaving.contains(id) else { return }
        show(.outside(terminal, group: id))
    }

    /// The conversation of one that ended.
    func openEnded(_ id: UUID) {
        see(id)
        show(.ended(id))
    }

    private func see(_ id: UUID) {
        seen.insert(id)
        if let notice = endings.removeValue(forKey: id), notices.has(notice) { notices.dismiss(notice) }
    }

    /// Whether what was said in this one stays when a terminal closes and ends it. Not when the person is ending it.
    func keepsConversation(_ id: UUID) -> Bool { !leaving.contains(id) && ledger.active[id]?.questions.isEmpty == false }

    /// The conversations that are still kept, for the menu.
    var keptConversations: [(id: UUID, title: String)] {
        guard let canvas = window?.canvasOnScreen else { return [] }
        let kept = conversations(canvas)
        return kept.map { group in
            let title = "Conversa de \(CleanName.withoutControls(group.name))"
            let isAlone = kept.count { $0.name == group.name } == 1
            return (group.id, isAlone ? title : "\(title), \(WireText.time(group.endedAt))")
        }
    }

    /// They pulled a wire from this terminal to the node.
    private func pull(_ terminal: UUID, to id: UUID) {
        guard service != nil, questions.canAsk, let group = group(id), !leaving.contains(id) else { return }
        guard live(id) != nil, !group.inside.contains(terminal) else { return open(id) }
        if group.outside.contains(terminal), role(of: terminal) != .asksAndAnswers { return openOutside(terminal, of: id) }
        if let agent = state(of: terminal)?.connectedAgent { show(.joining(terminal, group: id, agent)) }
    }

    // MARK: What the person does

    private func act(_ action: GroupAction) {
        guard let model = canvasView.groupPanel?.model, let subject, model.isAvailable(action) else { return }
        switch (action, subject) {
        case (.close, _): dismissPanel()
        case (.create, .draft(_, let agents)): create(agents, model)
        case (.join(let isOutside), .joining(let terminal, let group, let agent)):
            join(terminal, agent, group, isOutside: isOutside, model)
        case (.remove(let terminal), .members(let group)): remove(terminal, from: group)
        case (.confirm(let terminal), .members(let group)): confirm(terminal, in: group, model)
        case (.confirmAll, .members(let group)): confirmAll(group, model)
        case (.dissolve, .members(let group)): askToDissolve(group)
        case (.showConversation, .members(let group)): show(.conversation(group))
        case (.showTerminals, .conversation(let group)), (.showTerminals, .outside(_, let group)): show(.members(group))
        case (.goOn, .members(let group)), (.goOn, .conversation(let group)): goOn(group)
        case (.cancel(let question), _): cancel(question)
        case (.disconnect, .outside(let terminal, let group)): remove(terminal, from: group)
        case (.erase, .ended(let group)): askToErase(group)
        default: break
        }
    }

    /// They did not leave the panel since then, nor went to another one or to another project.
    private func isWanted(_ time: Int, _ canvas: CanvasController) -> Bool {
        showing == time && canvasView.groupPanel != nil && window?.canvasOnScreen === canvas
    }

    /// `nil` when there is nothing in it for the person, and trying again is all there is to do.
    private func text(of denial: GroupDenial, _ rows: [GroupRow]) -> String? {
        func name(_ terminal: TerminalID) -> String {
            rows.first { $0.id == terminal.value }.map { GroupText.named($0, among: rows) } ?? self.name(of: terminal.value)
        }
        return switch denial {
        case .terminal(_, .agentChanged): GroupText.agentChanged
        case .terminal(let terminal, .cannotReceive), .terminal(let terminal, .codexNotLinked):
            GroupText.refused(by: name(terminal))
        case .terminal: nil
        case .inOtherGroup(let terminal, let other): GroupText.isInOther(name(terminal), group(other)?.name ?? "outro grupo")
        case .tooFew: GroupText.tooFew
        case .full: GroupText.tooManyMembers
        case .tooMany: GroupText.tooManyGroups
        case .gone: GroupText.gone
        }
    }

    /// Of what the service did not do: in the panel, when it says why.
    private func explain(_ answer: GroupAnswer, _ rows: [GroupRow], _ otherwise: CanvasNotice, asked: Int) -> String? {
        if case .refused(let denial) = answer, let text = text(of: denial, rows) {
            environment().announceError(text)
            return text
        }
        notices.notifyInTurn(otherwise, asked: asked)
        return nil
    }

    /// The group is not in the document before the service has the permission.
    private func create(_ agents: [UUID: Agent], _ model: GroupPanelModel) {
        guard case .new(var draft) = model.page, draft.canCreate, let service, let canvas = window?.canvasOnScreen else { return }
        let rows = draft.inside + draft.outside
        let group = AgentGroup(id: UUID(), name: draft.chosenName, members: rows.map {
            GroupMember(terminal: TerminalID($0.id), agent: agents[$0.id], isOutside: $0.isOutside)
        })
        draft.isSending = true
        draft.error = nil
        model.page = .new(draft)
        forming.insert(group.id)
        Task { [weak self, draft, time = showing, offers = notices.offers] in
            let answer = await service.form(group)
            guard let self else { return }
            forming.remove(group.id)
            guard isWanted(time, canvas) else {
                if case .done = answer { await giveUp(group.id, service) }
                return
            }
            if case .done(let live) = answer {
                closePanel()
                guard place(live, canvas) else {
                    await giveUp(group.id, service)
                    return notices.notifyInTurn(.groupNotMade, asked: offers)
                }
                refresh()
                let only = draft.outside.count == 1 ? draft.outside.first?.name : nil
                let ready = CanvasNotice.groupReady(live.id, live.name, outside: draft.outside.count, only: only)
                return pauses.tell(ready, about: live.id, asked: offers)
            }
            var again = draft
            again.isSending = false
            again.error = explain(answer, rows, .groupNotMade, asked: offers)
            model.page = .new(again)
            // What changed in the terminals while it waited.
            refresh()
        }
    }

    /// The person did not get to have this one, and it does not show on its way out.
    private func giveUp(_ id: UUID, _ service: any GroupService) async {
        leaving.insert(id)
        _ = await service.dissolve(id)
        leaving.remove(id)
        refresh()
    }

    private func join(_ terminal: UUID, _ agent: Agent, _ id: UUID, isOutside: Bool, _ model: GroupPanelModel) {
        guard case .join(var join) = model.page, !join.isSending, isOutside || (join.obstacle == nil && join.way == .either),
              let service, let canvas = window?.canvasOnScreen, let group = group(id) else { return }
        join.isSending = true
        join.error = nil
        model.page = .join(join)
        let member = GroupMember(terminal: TerminalID(terminal), agent: agent, isOutside: isOutside)
        Task { [weak self, join, time = showing, offers = notices.offers] in
            let answer = await service.join(member, group: id)
            guard let self else { return }
            guard isWanted(time, canvas) else {
                // One that was already there stays, as the service says it is.
                if case .done = answer, group.member(terminal) == nil { _ = await service.leave(member.terminal, group: id) }
                return
            }
            if case .done(let live) = answer {
                closePanel()
                place(live, canvas)
                environment().announce(isOutside ? "\(join.row.name) ligado a \(join.group)." : "\(join.row.name) entrou em \(join.group).")
                return refresh()
            }
            var again = join
            again.isSending = false
            again.error = explain(answer, [join.row], .groupNotChanged, asked: offers)
            model.page = .join(again)
            refresh()
        }
    }

    /// The agent that is now in a terminal that was already there.
    private func confirm(_ terminal: UUID, in id: UUID, _ model: GroupPanelModel) {
        guard case .members(let members) = model.page, let row = (members.inside + members.outside).first(where: { $0.id == terminal }),
              row.needsConfirmation, let agent = row.agent, let service else { return }
        let member = GroupMember(terminal: TerminalID(terminal), agent: agent, isOutside: row.isOutside)
        send(from: model, members) { await service.join(member, group: id) } then: { [weak self] in
            self?.environment().announce("\(row.name) confirmado.")
        }
    }

    /// All at once, each one where it was.
    private func confirmAll(_ id: UUID, _ model: GroupPanelModel) {
        guard case .members(let members) = model.page, members.access == .inactive(canConfirm: true), let service,
              let group = group(id) else { return }
        let rows = members.inside + members.outside
        let allowed = AgentGroup(id: id, name: group.name, members: rows.map { row in
            GroupMember(terminal: TerminalID(row.id), agent: row.agent?.connects == true ? row.agent : nil, isOutside: row.isOutside)
        })
        send(from: model, members) { [weak self] in
            let answer = await service.form(allowed)
            if answer == .failed { self?.unanswered.insert(id) } else { self?.unanswered.remove(id) }
            return answer
        } then: { [weak self] in
            self?.closePanel()
            self?.environment().announce("Grupo \(group.name) confirmado.")
        }
    }

    private func send(
        from model: GroupPanelModel, _ members: GroupMembers, _ work: @escaping @MainActor () async -> GroupAnswer,
        then done: @escaping @MainActor () -> Void
    ) {
        guard let canvas = window?.canvasOnScreen else { return }
        var sending = members
        sending.isSending = true
        sending.error = nil
        model.page = .members(sending)
        Task { [weak self, members, time = showing, offers = notices.offers] in
            let answer = await work()
            // The person allowed it, wherever they are now.
            guard let self, isWanted(time, canvas) else { return }
            var again = members
            again.error = nil
            if case .done = answer {
                model.page = .members(again)
                done()
            } else {
                again.error = explain(answer, members.inside + members.outside, .groupNotChanged, asked: offers)
                model.page = .members(again)
            }
            refresh()
        }
    }

    // MARK: Leaving

    /// At once, unless only one would be left.
    private func remove(_ terminal: UUID, from id: UUID) {
        guard let service, let canvas = window?.canvasOnScreen, let group = group(id), let member = group.member(terminal) else { return }
        if !member.isOutside, group.inside.count < 3 { return askToDissolve(id, without: terminal) }
        let rows = rows(of: group)
        guard let row = rows.first(where: { $0.id == terminal }) else { return }
        // Only what the person had allowed comes back without asking them.
        let known = live(id)?.members.first { $0.terminal.value == terminal }, agent = known?.isAllowed == true ? known?.agent : nil
        // A group that only the canvas has takes anyone back.
        let isOnlyHere = connection.client != nil && live(id) == nil
        let left = CanvasNotice.groupLeft(
            GroupMember(terminal: TerminalID(terminal), agent: agent, isOutside: row.isOutside), id, group.name,
            who: GroupText.who(row, among: rows), canUndo: row.isOutside || isOnlyHere || role(of: terminal) != .onlyAsks
        )
        guard live(id) != nil else {
            // Only the canvas has this group, or there is no service to say what it has.
            canvas.setGroup(id, name: group.name, members: group.members.filter { $0 != member })
            if connection.client == nil { connection.owe(.member(TerminalID(terminal), group: id)) }
            closePanel()
            refresh()
            return notices.notifyForAMoment(left)
        }
        Task { [weak self, offers = notices.offers] in
            let exit = await service.leave(TerminalID(terminal), group: id)
            // The service may have gone away without a word of it.
            if exit == .left, let now = canvas.groups.first(where: { $0.id == id }), now.member(terminal) != nil {
                canvas.setGroup(id, name: now.name, members: now.members.filter { $0.terminal != terminal })
            }
            guard let self, window?.canvasOnScreen === canvas else { return }
            switch exit {
            case .left:
                closePanel()
                refresh()
                pauses.tell(left, about: id, asked: offers)
            case .wouldEnd: askToDissolve(id, without: terminal)
            case .failed: pauses.tell(.groupNotChanged, about: id, asked: offers)
            }
        }
    }

    /// Nothing that was cancelled goes again. The agent is the one that was allowed there, or `nil`. Another one comes back only
    /// by the card, as any that the person joins, and a terminal without an agent gives nothing to anybody.
    private func bringBack(_ member: GroupMember, to id: UUID, asked offers: Int) {
        guard let service, let canvas = window?.canvasOnScreen, let group = group(id) else {
            return notices.notifyInTurn(.groupNotChanged, asked: offers)
        }
        guard connection.client != nil else {
            // What they took out goes first, and then this one is as any other that comes in.
            Task { [weak self, connection, limit = environment().timeout] in
                let isBack = await connection.clientAfterCuts(of: id, within: limit) != nil
                guard let self, window?.canvasOnScreen === canvas else { return }
                guard isBack else { return notices.notifyInTurn(.groupNotChanged, asked: offers) }
                bringBack(member, to: id, asked: offers)
            }
            return
        }
        guard live(id) != nil else {
            let back = CanvasGroup.Member(terminal: member.terminal.value, isOutside: member.isOutside)
            if !canvas.setGroup(id, name: group.name, members: group.members + [back]) {
                notices.notifyInTurn(.groupNotChanged, asked: offers)
            }
            return refresh()
        }
        let terminal = member.terminal.value, agent = state(of: terminal)?.connectedAgent
        guard agent == nil || agent == member.agent else {
            return role(of: terminal) == .notLinked ? notices.notifyInTurn(.wireNotLinked, asked: offers) : pull(terminal, to: id)
        }
        Task { [weak self] in
            let answer = await service.join(GroupMember(terminal: member.terminal, agent: agent, isOutside: member.isOutside), group: id)
            guard let self, window?.canvasOnScreen === canvas else { return }
            switch answer {
            case .done(let live):
                place(live, canvas)
                refresh()
            // The window had not heard of it.
            case .refused(.terminal(_, .agentChanged)): pull(terminal, to: id)
            case .refused, .failed: pauses.tell(.groupNotChanged, about: id, asked: offers)
            }
        }
    }

    /// With `terminal`, because without it only one would be left.
    private func askToDissolve(_ id: UUID, without terminal: UUID? = nil) {
        guard let group = group(id) else { return }
        let rows = rows(of: group), outside = rows.filter(\.isOutside), name = CleanName.withoutControls(group.name)
        let isActive = live(id) != nil
        let content: DialogContent
        if let row = rows.first(where: { $0.id == terminal }), let last = rows.first(where: { !$0.isOutside && $0.id != terminal }) {
            content = .dissolving(name, without: row, leaving: last, outside: outside, isActive: isActive)
        } else {
            content = .dissolving(name, inside: group.inside.count, outside: outside, isActive: isActive)
        }
        ask(content) { [weak self] in self?.dissolve(id) } otherwise: { [weak self] in self?.open(id) }
    }

    private func ask(_ content: DialogContent, then work: @escaping () -> Void, otherwise back: @escaping () -> Void) {
        pauses.isAsking = true
        questions.show(content) { [weak self] answer in
            guard let self else { return }
            pauses.isAsking = false
            if answer == 1 { work() } else if answer != nil { back() }
            refresh()
        }
    }

    private func dissolve(_ id: UUID) {
        guard let service, let canvas = window?.canvasOnScreen, group(id) != nil, leaving.insert(id).inserted else { return }
        Task { [weak self, offers = notices.offers] in
            let isDone = await service.dissolve(id)
            guard let self else { return }
            leaving.remove(id)
            guard isDone else { return pauses.tell(.groupNotEnded, about: id, asked: offers) }
            canvas.removeGroup(id)
            guard window?.canvasOnScreen === canvas else { return }
            environment().announce("Grupo desfeito.")
            refresh()
        }
    }

    // MARK: Conversation

    private func cancel(_ question: UUID) {
        guard let service else { return }
        let asked = ledger.active.values.flatMap(\.questions).first { $0.id == question }
        // Who already has it may still answer.
        let isWhole = asked?.receipts.allSatisfy { if case .waiting = $0.state { true } else { false } } ?? true
        Task { [weak self, offers = notices.offers] in
            let result = await service.cancel(question)
            guard let self else { return }
            switch result {
            case .cancelled: environment().announce(isWhole ? "Pergunta cancelada." : "Cancelada para quem ainda esperava.")
            case .tooLate:
                goneAnyway.insert(question)
                refresh()
                environment().announce("A pergunta foi entregue antes do cancelamento.")
            case .failed: notices.notifyInTurn(.wireNotCancelled, asked: offers)
            }
        }
    }

    private func goOn(_ id: UUID) {
        guard let service else { return }
        Task { [weak self, offers = notices.offers] in
            if await !service.goOn(id) { self?.pauses.tell(.groupNotResumed, about: id, asked: offers) }
        }
    }

    private func askToErase(_ id: UUID) {
        guard let ended = ledger.ended[id] else { return }
        ask(.erasing(conversationOf: CleanName.withoutControls(ended.group.name))) { [weak self] in self?.erase(id) }
            otherwise: { [weak self] in self?.show(.ended(id)) }
    }

    private func erase(_ id: UUID) {
        guard let service else { return }
        Task { [weak self, offers = notices.offers] in
            let isDone = await service.erase(id)
            guard let self else { return }
            guard isDone else { return notices.notifyInTurn(.groupNotErased, asked: offers) }
            environment().announce("Conversa apagada.")
            refresh()
        }
    }
}
